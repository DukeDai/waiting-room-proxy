#!/usr/bin/env bash
set -uo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="${WR_RUN_DIR:-$PROJECT_DIR/.run}"

if [ -f "$RUN_DIR/logs/nginx.pid" ]; then
  PID="$(cat "$RUN_DIR/logs/nginx.pid")"
  if kill -0 "$PID" 2>/dev/null; then
    # graceful quit first, then fast shutdown, then kill: a graceful quit
    # waits for open keepalive connections and would keep the port bound
    kill -QUIT "$PID" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$PID" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$PID" 2>/dev/null; then
      kill -TERM "$PID" 2>/dev/null || true
      sleep 0.5
    fi
    if kill -0 "$PID" 2>/dev/null; then
      kill -KILL "$PID" 2>/dev/null || true
      sleep 0.3
    fi
    echo "[openresty] stopped (pid $PID)"
  fi
  # only drop the pid file once the process is really gone, otherwise a
  # later run would not be able to stop the lingering instance
  if ! kill -0 "$PID" 2>/dev/null; then
    find "$RUN_DIR/logs" -maxdepth 1 -name 'nginx.pid' -delete 2>/dev/null || true
  fi
fi

if [ -f "$RUN_DIR/redis.pid" ]; then
  PID="$(cat "$RUN_DIR/redis.pid")"
  if kill -0 "$PID" 2>/dev/null; then
    kill "$PID" 2>/dev/null || true
    echo "[redis] stopped (pid $PID)"
  fi
  find "$RUN_DIR" -maxdepth 1 -name 'redis.pid' -delete 2>/dev/null || true
fi
