"""Prints both HW10 tables. Installed on the web VMs next to server.py and run by
test.sh over SSH, using the same database settings as the server:

    sudo bash -c 'set -a; . /etc/hw10/web.env; /opt/hw10/venv/bin/python /opt/hw10/show_tables.py'
"""
import os
import sys

os.environ["USE_CLOUD_LOGGING"] = "0"
sys.argv = sys.argv[:1]

import sqlalchemy  # noqa: E402

from server import engine  # noqa: E402  (same connection settings as the web server)


def print_table(conn, sql, title):
    result = conn.execute(sqlalchemy.text(sql))
    cols = list(result.keys())
    rows = [["" if v is None else str(v) for v in r] for r in result]
    widths = [max([len(c)] + [len(r[i]) for r in rows]) for i, c in enumerate(cols)]
    line = "+" + "+".join("-" * (w + 2) for w in widths) + "+"
    print(f"\n{title} ({len(rows)} rows)")
    print(line)
    print("| " + " | ".join(c.ljust(w) for c, w in zip(cols, widths)) + " |")
    print(line)
    for r in rows:
        print("| " + " | ".join(v.ljust(w) for v, w in zip(r, widths)) + " |")
    print(line)


with engine.connect() as conn:
    print_table(conn, "SELECT request_id AS id, country, client_ip, gender, age, income,"
                      " is_banned, time_of_day AS time, requested_file, method,"
                      " status_code AS status, served_by FROM requests ORDER BY request_id",
                "requests (every application request; health probes are not stored)")
    print_table(conn, "SELECT failure_id AS id, request_id, request_time, requested_file,"
                      " method, error_code, served_by FROM failed_requests ORDER BY failure_id",
                "failed_requests (non-200 only)")
    print_table(conn, "SELECT served_by, status_code AS status, COUNT(*) AS n FROM requests"
                      " GROUP BY served_by, status_code ORDER BY served_by, status_code",
                "requests per backend and status")
