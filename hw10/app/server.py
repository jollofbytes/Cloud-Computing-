"""CS528 HW10 web server: the HW4/HW5 file server, run on two VMs behind a load balancer.

Same behavior as HW4/HW5:
  GET  /folder/1.html                -> file from the HW2 bucket (path from the URL)
  POST {"filename": "folder/1.html"} -> file from the HW2 bucket (name from the body)
  PUT DELETE HEAD CONNECT OPTIONS TRACE PATCH -> 501, logged ERROR
  missing file                       -> 404, logged WARNING
  forbidden country (X-country)      -> 400, logged CRITICAL + Pub/Sub message to the listener
  every request                      -> row in `requests`; non-200 also in `failed_requests`

New in HW10:
  * GET /healthz -> 200 "ok" for the load balancer's health check. It is answered
    before anything else, so probes never reach the database or the logs.
  * Every response carries `X-Backend: <vm name> (<zone>)`, and each DB row and log
    entry records which VM served it, so the failover test can see both backends.
  * At start-up the server creates any missing tables (CREATE TABLE IF NOT EXISTS),
    never drops anything, and holds a MySQL named lock while doing it, so the two web
    servers starting at the same moment cannot trip over each other.
  * On SIGTERM (VM stop) the server drains: /healthz answers 503 but real requests are
    still served for DRAIN_SECONDS, so the load balancer moves traffic away first.
"""
import datetime
import json
import logging
import os
import signal
import socket
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

import sqlalchemy
from google.api_core.exceptions import NotFound
from google.cloud import pubsub_v1, storage

PROJECT_ID = os.environ.get("PROJECT_ID", "solar-attic-508721-n0")
BUCKET_NAME = os.environ.get("BUCKET_NAME", "cs528hww2")
TOPIC_ID = os.environ.get("TOPIC_ID", "hw10-forbidden-requests")
PORT = int(os.environ.get("PORT", "80"))

DB_CONNECTION = os.environ.get("DB_CONNECTION", "")  # project:region:instance
DB_NAME = os.environ.get("DB_NAME", "hw10")
DB_USER = os.environ.get("DB_USER", "hw10-user")
DB_PASS = os.environ.get("DB_PASS", "")
DB_URL = os.environ.get("DB_URL")  # optional plain SQLAlchemy URL, for local testing only
USE_CLOUD_LOGGING = os.environ.get("USE_CLOUD_LOGGING", "1") == "1"

FORBIDDEN_COUNTRIES = {
    "north korea", "iran", "cuba", "myanmar", "iraq",
    "libya", "sudan", "zimbabwe", "syria",
}
HEALTH_PATH = "/healthz"
# On SIGTERM keep serving this long while /healthz says 503 ("lame duck"), so the
# load balancer takes this VM out of rotation before it stops answering.
DRAIN_SECONDS = int(os.environ.get("DRAIN_SECONDS", "30"))
draining = threading.Event()


def _zone():
    """The VM's zone from the metadata server ('' when not on GCE)."""
    try:
        req = urllib.request.Request(
            "http://metadata.google.internal/computeMetadata/v1/instance/zone",
            headers={"Metadata-Flavor": "Google"})
        return urllib.request.urlopen(req, timeout=2).read().decode().rsplit("/", 1)[-1]
    except OSError:
        return ""


HOSTNAME = socket.gethostname().split(".")[0]  # "hw10-web-a", not the full internal DNS name
ZONE = _zone()
BACKEND = f"{HOSTNAME} ({ZONE})" if ZONE else HOSTNAME

# ---------------------------------------------------------------- shared clients
bucket = storage.Client(project=PROJECT_ID).bucket(BUCKET_NAME)
publisher = pubsub_v1.PublisherClient()
topic_path = publisher.topic_path(PROJECT_ID, TOPIC_ID)

log = logging.getLogger("hw10-file-server")
log.setLevel(logging.INFO)
log.addHandler(logging.StreamHandler())
if USE_CLOUD_LOGGING:
    from google.cloud import logging as cloud_logging
    from google.cloud.logging.handlers import CloudLoggingHandler
    log.addHandler(CloudLoggingHandler(cloud_logging.Client(project=PROJECT_ID),
                                       name="hw10-file-server"))


def log_event(level, message, **fields):
    """Log with the HW4 severity, plus structured fields (status, backend, ...)."""
    log.log(level, message, extra={"json_fields": {"backend": BACKEND, **fields}})


# ---------------------------------------------------------------- database
def make_engine():
    """Connection pool. The Cloud SQL Python Connector authenticates with the VM's
    service account (roles/cloudsql.client): no IP allow-list and no proxy process."""
    pool = dict(pool_size=5, max_overflow=5, pool_timeout=30, pool_recycle=1800,
                pool_pre_ping=True)
    if DB_URL:
        return sqlalchemy.create_engine(DB_URL, **pool)
    from google.cloud.sql.connector import Connector
    connector = Connector()
    return sqlalchemy.create_engine(
        "mysql+pymysql://",
        creator=lambda: connector.connect(DB_CONNECTION, "pymysql", user=DB_USER,
                                          password=DB_PASS, db=DB_NAME),
        **pool)


engine = make_engine()

# HW5 fields, plus the HTTP method and which backend VM served the request.
SCHEMA = [
    """CREATE TABLE IF NOT EXISTS requests (
        request_id      BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
        country         VARCHAR(64)  NULL,               -- X-country
        client_ip       VARCHAR(45)  NULL,               -- X-client-IP (else the TCP peer)
        gender          VARCHAR(16)  NULL,               -- X-gender
        age             VARCHAR(16)  NULL,               -- X-age
        income          VARCHAR(16)  NULL,               -- X-income
        is_banned       BOOLEAN      NOT NULL DEFAULT FALSE,
        time_of_day     DATETIME     NULL,               -- X-time
        requested_file  VARCHAR(512) NOT NULL,
        method          VARCHAR(10)  NOT NULL,
        status_code     SMALLINT     NOT NULL,
        served_by       VARCHAR(64)  NOT NULL,           -- web VM that answered
        received_at     TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
        PRIMARY KEY (request_id),
        INDEX idx_status (status_code)
    )""",
    """CREATE TABLE IF NOT EXISTS failed_requests (
        failure_id      BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
        request_id      BIGINT UNSIGNED NOT NULL,        -- the matching row in `requests`
        request_time    DATETIME(3)  NOT NULL,           -- when the server received it (UTC)
        requested_file  VARCHAR(512) NOT NULL,
        method          VARCHAR(10)  NOT NULL,
        error_code      SMALLINT     NOT NULL,           -- 400 / 404 / 501
        served_by       VARCHAR(64)  NOT NULL,
        PRIMARY KEY (failure_id),
        INDEX idx_error (error_code)
    )""",
]
schema_ready = threading.Event()


def init_schema():
    """Create missing tables. Never drops or truncates, so existing rows survive.

    Both web servers boot at the same time, so each first takes the MySQL named lock
    'hw10_schema'. The second one waits until the first is done, then finds the
    tables already there (IF NOT EXISTS makes it a no-op). Retries until Cloud SQL
    accepts connections (it may still be starting).
    """
    attempt = 0
    while True:
        attempt += 1
        try:
            with engine.connect() as conn:
                got = conn.execute(sqlalchemy.text("SELECT GET_LOCK('hw10_schema', 60)")).scalar()
                if got != 1:
                    raise RuntimeError("timed out waiting for the schema lock")
                try:
                    for stmt in SCHEMA:
                        conn.execute(sqlalchemy.text(stmt))
                    conn.commit()
                finally:
                    conn.execute(sqlalchemy.text("SELECT RELEASE_LOCK('hw10_schema')"))
                tables = [r[0] for r in conn.execute(sqlalchemy.text("SHOW TABLES"))]
            print(f"Schema ready (attempt {attempt}): tables = {tables}", flush=True)
            schema_ready.set()
            return
        except Exception as e:  # DB not reachable yet: wait and try again
            print(f"Schema init attempt {attempt} failed: {e}", flush=True)
            time.sleep(min(5 * attempt, 30))


INSERT_REQUEST = sqlalchemy.text(
    "INSERT INTO requests (country, client_ip, gender, age, income, is_banned,"
    " time_of_day, requested_file, method, status_code, served_by)"
    " VALUES (:country, :client_ip, :gender, :age, :income, :is_banned,"
    " :time_of_day, :requested_file, :method, :status_code, :served_by)")
INSERT_FAILED = sqlalchemy.text(
    "INSERT INTO failed_requests (request_id, request_time, requested_file, method,"
    " error_code, served_by)"
    " VALUES (:request_id, :request_time, :requested_file, :method, :error_code, :served_by)")


def save_to_db(info, status):
    """One transaction: the request row, plus a failed_requests row if status != 200."""
    if not schema_ready.wait(timeout=10):
        log_event(logging.ERROR, "DB insert skipped: schema not ready yet", status=status)
        return
    try:
        with engine.begin() as conn:
            row = {k: info[k] for k in ("country", "client_ip", "gender", "age", "income",
                                        "is_banned", "time_of_day", "requested_file", "method")}
            result = conn.execute(INSERT_REQUEST,
                                  {**row, "status_code": status, "served_by": HOSTNAME})
            if status != 200:
                conn.execute(INSERT_FAILED, {
                    "request_id": result.lastrowid, "request_time": info["request_time"],
                    "requested_file": info["requested_file"], "method": info["method"],
                    "error_code": status, "served_by": HOSTNAME})
    except Exception as e:  # a DB problem must never take the web server down
        log_event(logging.ERROR, f"DB insert failed: {e}", status=status)


def parse_client_time(value):
    """X-time looks like '2026-12-08 13:00:00'. Returns a datetime, or None."""
    try:
        return datetime.datetime.strptime(value.strip(), "%Y-%m-%d %H:%M:%S")
    except (AttributeError, ValueError):
        return None


# ---------------------------------------------------------------- request handler
class FileServer(BaseHTTPRequestHandler):
    server_version = "hw10-file-server"

    def log_message(self, *args):  # no default one-line-per-request stderr log
        pass

    def extract_request_info(self):
        h = self.headers
        country = (h.get("X-country") or "").strip()
        if self.command == "POST":
            filename = self.filename_from_body()
        else:
            filename = unquote(urlparse(self.path).path)
        return {
            "country": country or None,
            "client_ip": (h.get("X-client-IP") or "").strip() or self.client_address[0],
            "gender": (h.get("X-gender") or "").strip() or None,
            "age": (h.get("X-age") or "").strip() or None,
            "income": (h.get("X-income") or "").strip() or None,
            "is_banned": country.lower() in FORBIDDEN_COUNTRIES,
            "time_of_day": parse_client_time(h.get("X-time")),
            "requested_file": filename.lstrip("/")[:512],
            "method": self.command[:10],
            "request_time": datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None),
        }

    def filename_from_body(self):
        """POST: accept JSON {"filename": ...}, a form field filename=..., or the raw body."""
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length).decode("utf-8", errors="replace").strip()
        try:
            return str(json.loads(raw).get("filename", ""))
        except (ValueError, AttributeError):
            pass
        form = parse_qs(raw)
        if "filename" in form:
            return form["filename"][0]
        return raw

    @staticmethod
    def read_file(filename):
        """Download from the HW2 bucket. Returns bytes, or None if it doesn't exist."""
        try:
            return bucket.blob(filename).download_as_bytes()
        except (NotFound, ValueError):  # ValueError = empty file name
            return None

    def send_reply(self, status, body, content_type="text/plain"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Backend", BACKEND)
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":  # a HEAD reply must not have a body
            self.wfile.write(body)
        self.close_connection = True

    def handle_request(self):
        # Load balancer health probe: answer at once, no DB row, no log entry.
        if self.command == "GET" and urlparse(self.path).path == HEALTH_PATH:
            if draining.is_set():  # shutting down: ask the LB to stop sending new traffic
                return self.send_reply(503, "draining")
            return self.send_reply(200, "ok")

        info = self.extract_request_info()
        filename = info["requested_file"]

        if self.command not in ("GET", "POST"):
            status, body, ctype = 501, "501 Not Implemented", "text/plain"
            log_event(logging.ERROR, f"501 Not Implemented: {self.command} {self.path}",
                      status=501, method=self.command, file=filename)

        elif info["is_banned"]:
            status, ctype = 400, "text/plain"
            body = f"400 Permission denied: requests from {info['country']} are not allowed"
            log_event(logging.CRITICAL, f"Forbidden request from {info['country']} for {filename}",
                      status=400, method=self.command, file=filename, country=info["country"])
            msg = {"country": info["country"], "filename": filename,
                   "method": self.command, "backend": BACKEND}
            publisher.publish(topic_path, json.dumps(msg).encode("utf-8"))  # non-blocking

        else:
            content = self.read_file(filename)
            if content is None:
                status, body, ctype = 404, "404 Not Found", "text/plain"
                log_event(logging.WARNING, f"404 Not Found: {filename}",
                          status=404, method=self.command, file=filename)
            else:
                status, body, ctype = 200, content, "text/html"

        self.send_reply(status, body, ctype)  # reply first: the client never waits on the DB
        save_to_db(info, status)

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_PATCH = do_OPTIONS = handle_request
    do_CONNECT = do_TRACE = handle_request


if __name__ == "__main__":
    print(f"{BACKEND}: serving gs://{BUCKET_NAME} on port {PORT}, "
          f"database {DB_URL or DB_CONNECTION}", flush=True)
    threading.Thread(target=init_schema, daemon=True).start()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), FileServer)
    server.daemon_threads = True

    def start_draining(*_):
        """SIGTERM (VM stop / systemctl stop): fail the health check first, keep serving
        real requests for DRAIN_SECONDS so the load balancer can move traffic away, then exit."""
        if draining.is_set():
            return
        draining.set()
        print(f"{BACKEND}: SIGTERM - draining: /healthz now 503, exiting in {DRAIN_SECONDS} s",
              flush=True)
        threading.Timer(DRAIN_SECONDS, server.shutdown).start()

    signal.signal(signal.SIGTERM, start_draining)
    try:
        server.serve_forever()
    finally:
        print(f"{BACKEND}: shutting down", flush=True)
