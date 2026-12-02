"""HW9 web server: the HW4 file server, now running in a container on GKE.

Same behavior as HW4:
  GET  /folder/1.html                -> file comes from the URL path
  POST {"filename": "folder/1.html"} -> file comes from the request body
  PUT, DELETE, HEAD, CONNECT,
  OPTIONS, TRACE, PATCH              -> 501 Not Implemented (logged to Cloud Logging)
  missing file                       -> 404 Not Found       (logged to Cloud Logging)
  forbidden country (X-country)      -> 400, logged CRITICAL, sent to the second app
                                        (on its own VM) through Pub/Sub

Changes from HW4 (only what running in a container needs):
  * Listens on port 8080 (a non-root container can't use port 80; the Kubernetes
    LoadBalancer Service maps port 80 -> 8080).
  * Stops cleanly on SIGTERM, which Kubernetes sends when it replaces a pod.
  * Logs record which pod handled the request.
Credentials: none in the code or the image. On GKE the pod runs as the Kubernetes
service account hw9-ksa, which Workload Identity maps to the Google service account
hw9-server-sa (bucket read, Pub/Sub publish, log write only).
"""
import json
import os
import signal
import socket
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

from google.api_core.exceptions import NotFound
from google.cloud import logging as cloud_logging
from google.cloud import pubsub_v1, storage

BUCKET_NAME = os.environ.get("BUCKET_NAME", "cs528hww2")
PROJECT_ID = os.environ.get("PROJECT_ID", "solar-attic-508721-n0")
TOPIC_ID = os.environ.get("TOPIC_ID", "forbidden-requests")
PORT = int(os.environ.get("PORT", "8080"))
POD_NAME = os.environ.get("HOSTNAME", socket.gethostname())  # Kubernetes sets HOSTNAME = pod name

FORBIDDEN_COUNTRIES = {
    "north korea", "iran", "cuba", "myanmar", "iraq",
    "libya", "sudan", "zimbabwe", "syria",
}

# Created once at startup and shared by every request
bucket = storage.Client(project=PROJECT_ID).bucket(BUCKET_NAME)
publisher = pubsub_v1.PublisherClient()
topic_path = publisher.topic_path(PROJECT_ID, TOPIC_ID)
logger = cloud_logging.Client(project=PROJECT_ID).logger("hw9-file-server")


def log(severity, message, **fields):
    """Structured entry in Cloud Logging (log name hw9-file-server), plus a console copy."""
    print(f"[{severity}] {message}", flush=True)
    try:
        logger.log_struct({"message": message, "pod": POD_NAME, **fields}, severity=severity)
    except Exception as e:  # a logging problem must never break the response
        print(f"[ERROR] Cloud Logging write failed: {e}", flush=True)


class FileServer(BaseHTTPRequestHandler):

    def log_message(self, *args):  # no default one-line-per-request stderr log
        pass

    # ---------- helpers ----------
    def respond(self, status, body, content_type="text/plain"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":  # HEAD responses must not have a body
            self.wfile.write(body)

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

    def serve_file(self, filename):
        filename = filename.lstrip("/")
        country = self.headers.get("X-country", "").strip()

        # 400: forbidden country -> CRITICAL log + tell the second app
        if country.lower() in FORBIDDEN_COUNTRIES:
            msg = {"country": country, "filename": filename, "method": self.command}
            log("CRITICAL", f"Forbidden request from {country} for {filename}", status=400, **msg)
            publisher.publish(topic_path, json.dumps(msg).encode("utf-8")).result()
            self.respond(400, f"400 Permission denied: requests from {country} are not allowed")
            return

        # 200 or 404
        try:
            content = bucket.blob(filename).download_as_bytes()
        except (NotFound, ValueError):  # ValueError = empty filename
            log("WARNING", f"404 Not Found: {filename}",
                status=404, method=self.command, filename=filename)
            self.respond(404, "404 Not Found")
            return
        self.respond(200, content, "text/html")

    def not_implemented(self):
        log("ERROR", f"501 Not Implemented: {self.command} {self.path}",
            status=501, method=self.command, path=self.path)
        self.respond(501, "501 Not Implemented")

    # ---------- HTTP methods ----------
    def do_GET(self):
        self.serve_file(unquote(urlparse(self.path).path))

    def do_POST(self):
        self.serve_file(self.filename_from_body())

    do_PUT = do_DELETE = do_HEAD = do_CONNECT = do_OPTIONS = do_TRACE = do_PATCH = not_implemented


if __name__ == "__main__":
    print(f"Pod {POD_NAME} serving gs://{BUCKET_NAME} on port {PORT}", flush=True)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))  # Kubernetes stops pods with SIGTERM
    server = ThreadingHTTPServer(("0.0.0.0", PORT), FileServer)
    server.daemon_threads = True
    server.serve_forever()
