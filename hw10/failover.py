"""HW10 step 5: load-balancer failover test (run by failover.sh; Python standard library only).

1. Sends one request every --interval seconds through the load balancer and records
   the status code and the X-Backend header (which web VM answered).
2. After --before seconds it stops one web VM (`gcloud compute instances stop`).
3. Keeps sending requests for --after seconds more, then prints:
     - a timeline in 5-second buckets (answers per backend, errors),
     - every failed request (timeout / refused / reset),
     - the failover time: from the stop command until the last request that failed
       or was answered by the stopped VM. After that point every request was served
       by the surviving VM. Target (HW8): under 60 s.
"""
import argparse
import collections
import http.client
import socket
import subprocess
import threading
import time
from urllib.parse import urlparse

HEADERS = {"X-country": "United States", "X-client-IP": "73.1.2.3", "X-gender": "Female",
           "X-age": "26-35", "X-income": "60k-100k"}


def one_request(url, timeout):
    """Returns (status or None, backend or None, error text or None)."""
    u = urlparse(url)
    conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=timeout)
    try:
        headers = {**HEADERS, "X-time": time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime())}
        conn.request("GET", u.path, headers=headers)
        r = conn.getresponse()
        r.read()
        return r.status, r.getheader("X-Backend", "?"), None
    except socket.timeout:
        return None, None, "timeout"
    except ConnectionRefusedError:
        return None, None, "connection refused"
    except ConnectionResetError:
        return None, None, "connection reset"
    except (http.client.HTTPException, OSError) as e:
        return None, None, type(e).__name__
    finally:
        conn.close()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--url", required=True)
    p.add_argument("--vm", required=True, help="web VM to stop")
    p.add_argument("--zone", required=True)
    p.add_argument("--before", type=float, default=15, help="seconds of traffic before the stop")
    p.add_argument("--after", type=float, default=90, help="seconds of traffic after the stop")
    p.add_argument("--interval", type=float, default=0.5)
    p.add_argument("--timeout", type=float, default=2.0)
    a = p.parse_args()

    results = []                      # (t, status, backend, error)
    events = {}
    t0 = time.time()

    def stop_vm():
        events["stop_sent"] = time.time()
        print(f"[+{events['stop_sent'] - t0:6.1f}s] gcloud compute instances stop {a.vm}", flush=True)
        subprocess.run(["gcloud", "compute", "instances", "stop", a.vm, f"--zone={a.zone}", "--quiet"],
                       capture_output=True, text=True)
        events["stop_done"] = time.time()
        print(f"[+{events['stop_done'] - t0:6.1f}s] {a.vm} is stopped "
              f"(gcloud returned after {events['stop_done'] - events['stop_sent']:.1f} s)", flush=True)

    stopper = None
    print(f"Sending a request every {a.interval}s to {a.url} (timeout {a.timeout}s)", flush=True)
    while True:
        now = time.time()
        if stopper is None and now - t0 >= a.before:
            stopper = threading.Thread(target=stop_vm)
            stopper.start()
        if "stop_sent" in events and now - events["stop_sent"] >= a.after:
            break
        status, backend, err = one_request(a.url, a.timeout)
        results.append((now, status, backend, err))
        if err or status != 200:
            print(f"[+{now - t0:6.1f}s] FAILED: {err or status}", flush=True)
        time.sleep(max(0.0, a.interval - (time.time() - now)))
    stopper.join()

    t_stop = events["stop_sent"]
    stopped_name = a.vm
    ok = lambda r: r[3] is None and r[1] == 200

    # ---- timeline
    print("\nTimeline (seconds relative to the stop command; 5-second buckets)")
    print(f"{'window':>13} | {'requests':>8} | answered by")
    buckets = collections.OrderedDict()
    for r in results:
        b = int((r[0] - t_stop) // 5) * 5
        buckets.setdefault(b, collections.Counter())[r[2] if ok(r) else f"ERROR {r[3] or r[1]}"] += 1
    for b, c in buckets.items():
        print(f"{b:+5d}..{b + 5:+5d}s | {sum(c.values()):8d} | "
              + ", ".join(f"{k}: {v}" for k, v in sorted(c.items())))

    before = [r for r in results if r[0] < t_stop]
    after = [r for r in results if r[0] >= t_stop]
    print("\nBefore the stop:", dict(collections.Counter(r[2] if ok(r) else "ERROR" for r in before)))
    print("After the stop: ", dict(collections.Counter(r[2] if ok(r) else "ERROR" for r in after)))

    failed = [r for r in results if not ok(r)]
    print(f"\nFailed requests: {len(failed)} of {len(results)}")
    for r in failed:
        print(f"  {r[0] - t_stop:+6.1f}s  {r[3] or r[1]}")

    # last request (after the stop) that failed or still reached the stopped VM
    bad_after = [r for r in after if not ok(r) or (r[2] or "").startswith(stopped_name)]
    survivors = {r[2] for r in after if ok(r) and not (r[2] or "").startswith(stopped_name)}
    print()
    if bad_after:
        last_bad = bad_after[-1][0]
        settled = [r for r in after if r[0] > last_bad]
        print(f"Last request that failed or hit {stopped_name}: {last_bad - t_stop:+.1f} s after the stop command")
        print(f"FAILOVER TIME: {last_bad - t_stop:.1f} s (target: under 60 s) -> "
              f"{'MET' if last_bad - t_stop < 60 else 'NOT MET'}")
        print(f"After that: {len(settled)} requests, all 200, all from {', '.join(sorted(survivors))}")
    else:
        print("FAILOVER TIME: 0 s - no request failed or reached the stopped VM after the stop command")
    if "stop_done" in events:
        print(f"(gcloud reported {stopped_name} stopped {events['stop_done'] - t_stop:.1f} s after the stop command)")
    print(f"Errors/timeouts after the stop: "
          f"{dict(collections.Counter(r[3] or str(r[1]) for r in after if not ok(r))) or 'none'}")


if __name__ == "__main__":
    main()
