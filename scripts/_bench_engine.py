#!/usr/bin/env python3
"""Benchmark for the waiting-room Redis engine.

Measures the real EVAL throughput of conf/lua/wr/engine.script.lua at a given
queue depth, using raw RESP over a socket (no redis client library needed).

  _bench_engine.py --fill 100000
  _bench_engine.py --mode poll --threads 50 --duration 10
  _bench_engine.py --mode admit --threads 50 --duration 10
"""
import argparse
import os
import socket
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.dirname(HERE)
SCRIPT_PATH = os.path.join(PROJECT, "conf", "lua", "wr", "engine.script.lua")


def resp(*parts):
    out = [b"*%d\r\n" % len(parts)]
    for p in parts:
        if isinstance(p, str):
            p = p.encode()
        out.append(b"$%d\r\n" % len(p))
        out.append(p)
        out.append(b"\r\n")
    return b"".join(out)


def cmd(*parts):
    return resp(*parts)


class Conn:
    def __init__(self, host, port, timeout=10):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.buf = b""

    def send(self, payload):
        self.sock.sendall(payload)

    def read_reply(self):
        head = self._read_line()
        t, rest = head[:1], head[1:]
        if t in (b"+", b"-", b":"):
            return rest
        if t == b"$":
            n = int(rest)
            if n == -1:
                return None
            return self._read_exact(n + 2)[:-2]
        if t == b"*":
            n = int(rest)
            if n == -1:
                return None
            return [self.read_reply() for _ in range(n)]
        raise RuntimeError("unexpected reply: %r" % head)

    def _read_line(self):
        while b"\r\n" not in self.buf:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise RuntimeError("connection closed")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\r\n", 1)
        return line

    def _read_exact(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise RuntimeError("connection closed")
            self.buf += chunk
        data, self.buf = self.buf[:n], self.buf[n:]
        return data

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def fill(host, port, prefix, count, batch=2000):
    conn = Conn(host, port)
    now = int(time.time() * 1000)
    sids = ["%032x" % i for i in range(count)]
    for start in range(0, count, batch):
        chunk = sids[start:start + batch]
        pipe = [cmd("ZADD", prefix + ":queue", str(start + j + 1), sid)
                for j, sid in enumerate(chunk)]
        pipe += [cmd("ZADD", prefix + ":queue_ts", str(now), sid) for sid in chunk]
        pipe += [cmd("ZADD", prefix + ":queue_hb", str(now), sid) for sid in chunk]
        pipe += [cmd("HSET", prefix + ":session:" + sid, "queued_at", str(now))
                 for sid in chunk]
        pipe += [cmd("PEXPIRE", prefix + ":session:" + sid, "3600000")
                 for sid in chunk]
        conn.send(b"".join(pipe))
        for _ in pipe:
            conn.read_reply()
    conn.close()
    return sids


def eval_payload(script, prefix, cmd_name, sid, now_ms, max_active, rate, burst,
                 ttl_ms, promo_ms, avg_ms, max_queue, queue_ttl, bind_ip=0,
                 hb_timeout=30000, reap_batch=1000, promote_batch=500):
    keys = [prefix + ":sessions", prefix + ":queue", prefix + ":seq",
            prefix + ":bucket", prefix + ":queue_ts", prefix + ":queue_hb"]
    args = [cmd_name, str(now_ms), sid, str(ttl_ms), str(promo_ms), str(max_active),
            str(rate), str(burst), str(avg_ms), prefix, "10.0.0.1", "bench",
            str(max_queue), str(queue_ttl), str(bind_ip), str(hb_timeout),
            str(reap_batch), str(promote_batch)]
    return resp("EVAL", script, str(len(keys)), *keys, *args)


def fill_active(host, port, prefix, count, batch=2000):
    """Occupy the admission slots so the queue cannot be promoted away."""
    conn = Conn(host, port)
    now = int(time.time() * 1000) + 3600000
    for start in range(0, count, batch):
        pipe = []
        for i in range(start, min(start + batch, count)):
            sid = "f%031x" % i
            pipe.append(cmd("ZADD", prefix + ":sessions", str(now), sid))
        conn.send(b"".join(pipe))
        for _ in pipe:
            conn.read_reply()
    conn.close()


def redis_cmd(host, port, *parts):
    conn = Conn(host, port)
    conn.send(cmd(*parts))
    out = conn.read_reply()
    conn.close()
    return out


def worker(host, port, script, prefix, mode, sid, stop_at, cfg, stats, lock):
    conn = Conn(host, port)
    lat = []
    ops = 0
    n = 0
    try:
        while time.time() < stop_at:
            now_ms = int(time.time() * 1000)
            if mode == "admit":
                use_sid = "%032x%08x" % (n, int(now_ms) & 0xFFFFFFFF)
            else:
                use_sid = sid
            payload = eval_payload(script, prefix, mode, use_sid, now_ms, **cfg)
            t0 = time.perf_counter()
            conn.send(payload)
            conn.read_reply()
            lat.append((time.perf_counter() - t0) * 1000.0)
            ops += 1
            n += 1
    finally:
        conn.close()
    with lock:
        stats["ops"] += ops
        stats["lat"].extend(lat)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=6399)
    ap.add_argument("--prefix", default="bench:{wr}")
    ap.add_argument("--mode", default="poll", choices=["poll", "admit", "renew"])
    ap.add_argument("--threads", type=int, default=50)
    ap.add_argument("--duration", type=float, default=10.0)
    ap.add_argument("--fill", type=int, default=0)
    ap.add_argument("--fill-active", type=int, default=0)
    ap.add_argument("--max-active", type=int, default=100000)
    ap.add_argument("--rate", type=int, default=0)
    ap.add_argument("--burst", type=int, default=1000)
    ap.add_argument("--sid-index", type=int, default=0)
    args = ap.parse_args()

    with open(SCRIPT_PATH, "r") as fh:
        script = fh.read()

    sids = []
    if args.fill_active:
        fill_active(args.host, args.port, args.prefix, args.fill_active)
        print("occupied %d admission slots in %s" % (args.fill_active, args.prefix))
    if args.fill:
        sids = fill(args.host, args.port, args.prefix, args.fill)
        print("filled %d waiting visitors into %s" % (args.fill, args.prefix))

    if args.duration <= 0:
        print("state: queued=%s active=%s" % (
            redis_cmd(args.host, args.port, "ZCARD", args.prefix + ":queue"),
            redis_cmd(args.host, args.port, "ZCARD", args.prefix + ":sessions")))
        return 0

    cfg = dict(max_active=args.max_active, rate=args.rate, burst=args.burst,
               ttl_ms=300000, promo_ms=60000, avg_ms=300000, max_queue=1000000,
               queue_ttl=1800000, hb_timeout=30000, reap_batch=1000,
               promote_batch=500)

    sid = sids[args.sid_index % len(sids)] if sids else ("%032x" % args.sid_index)

    stats = {"ops": 0, "lat": []}
    lock = threading.Lock()
    stop_at = time.time() + args.duration
    threads = [threading.Thread(target=worker,
                                args=(args.host, args.port, script, args.prefix,
                                      args.mode, sid, stop_at, cfg, stats, lock))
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

    print("mode=%s threads=%d queued=%d  ops=%d  elapsed=%.1fs  QPS=%.0f"
          % (args.mode, args.threads, len(sids), stats["ops"], elapsed,
             stats["ops"] / elapsed))
    print("  latency ms: p50=%.2f p95=%.2f p99=%.2f max=%.2f"
          % (pct(.50), pct(.95), pct(.99), lat[-1]))
    conn = Conn(args.host, args.port)
    conn.send(cmd("ZCARD", args.prefix + ":queue"))
    left = conn.read_reply()
    conn.send(cmd("ZCARD", args.prefix + ":sessions"))
    act = conn.read_reply()
    conn.close()
    print("  state after: queued=%s active=%s" % (left, act))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
