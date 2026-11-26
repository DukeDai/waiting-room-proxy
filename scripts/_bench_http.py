#!/usr/bin/env python3
"""HTTP load generator for the waiting-room edge (keep-alive, one thread per
connection). Used to measure what a single nginx node can actually serve.

  _bench_http.py --url http://127.0.0.1:8200/_wr/status --threads 50 --duration 10
"""
import argparse
import http.client
import threading
import time
import urllib.parse


def worker(host, port, path, stop_at, stats, lock, cookie):
    conn = http.client.HTTPConnection(host, port, timeout=10)
    headers = {"Accept": "application/json", "Connection": "keep-alive"}
    if cookie:
        headers["Cookie"] = cookie
    lat = []
    ops = 0
    status = {}
    try:
        while time.time() < stop_at:
            t0 = time.perf_counter()
            try:
                conn.request("GET", path, headers=headers)
                resp = conn.getresponse()
                resp.read()
                code = str(resp.status)
            except Exception:
                try:
                    conn.close()
                except Exception:
                    pass
                conn = http.client.HTTPConnection(host, port, timeout=10)
                continue
            lat.append((time.perf_counter() - t0) * 1000.0)
            status[code] = status.get(code, 0) + 1
            ops += 1
    finally:
        try:
            conn.close()
        except Exception:
            pass
    with lock:
        stats["ops"] += ops
        stats["lat"].extend(lat)
        for k, v in status.items():
            stats["status"][k] = stats["status"].get(k, 0) + v


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8200/_wr/status")
    ap.add_argument("--threads", type=int, default=50)
    ap.add_argument("--duration", type=float, default=10.0)
    ap.add_argument("--cookie", default="")
    args = ap.parse_args()

    u = urllib.parse.urlparse(args.url)
    port = u.port or (443 if u.scheme == "https" else 80)
    path = u.path or "/"
    if u.query:
        path += "?" + u.query

    stats = {"ops": 0, "lat": [], "status": {}}
    lock = threading.Lock()
    stop_at = time.time() + args.duration
    threads = [threading.Thread(target=worker,
                                args=(u.hostname, port, path, stop_at, stats, lock,
                                      args.cookie))
               for _ in range(args.threads)]
    t0 = time.time()
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    elapsed = time.time() - t0

    lat = sorted(stats["lat"])
    if not lat:
        print("no samples")
        return 1

    def pct(p):
        return lat[min(len(lat) - 1, int(len(lat) * p))]

    print("url=%s threads=%d ops=%d elapsed=%.1fs QPS=%.0f"
          % (path, args.threads, stats["ops"], elapsed, stats["ops"] / elapsed))
    print("  status: %s" % stats["status"])
    print("  latency ms: p50=%.2f p95=%.2f p99=%.2f max=%.2f"
          % (pct(.50), pct(.95), pct(.99), lat[-1]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
