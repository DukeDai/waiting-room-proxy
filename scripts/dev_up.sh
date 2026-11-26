#!/usr/bin/env bash
# Start a local redis + openresty pair for development / testing.
#
# nginx runs in the foreground (daemon off) as a child of this script: a
# daemonized nginx detaches from the session and cannot be stopped reliably
# in restricted environments.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="${WR_RUN_DIR:-$PROJECT_DIR/.run}"
REDIS_PORT="${WR_REDIS_LISTEN_PORT:-6399}"
HTTP_PORT="${WR_HTTP_PORT:-8080}"
UPSTREAM_PORT="${WR_UPSTREAM_PORT:-8090}"

find_openresty() {
  if command -v openresty >/dev/null 2>&1; then command -v openresty; return; fi
  for c in /opt/homebrew/opt/openresty/bin/openresty /usr/local/opt/openresty/bin/openresty; do
    [ -x "$c" ] && { echo "$c"; return; }
  done
  # locally built from source (scripts/build_openresty.sh)
  for c in "$PROJECT_DIR/.run/openresty/nginx/sbin/nginx"; do
    [ -x "$c" ] && { echo "$c"; return; }
  done
  echo ""
}

OPENRESTY="$(find_openresty)"
if [ -z "$OPENRESTY" ]; then
  echo "openresty not found. Run scripts/build_openresty.sh or: brew install openresty" >&2
  exit 1
fi
if ! command -v redis-server >/dev/null 2>&1; then
  echo "redis-server not found. Install with: brew install redis" >&2
  exit 1
fi

mkdir -p "$RUN_DIR/logs"
rm -rf "$RUN_DIR/conf"
cp -R "$PROJECT_DIR/conf" "$RUN_DIR/conf"

perl -pi -e "s/listen 8080;/listen ${HTTP_PORT};/" "$RUN_DIR/conf/nginx.conf"
perl -pi -e "s/listen 8090;/listen ${UPSTREAM_PORT};/" "$RUN_DIR/conf/nginx.conf"
perl -pi -e "s|http://127.0.0.1:8090|http://127.0.0.1:${UPSTREAM_PORT}|" "$RUN_DIR/conf/nginx.conf"

# ---- stop a previous instance (env changes need a real restart) ----------
if [ -f "$RUN_DIR/logs/nginx.pid" ]; then
  OLD_PID="$(cat "$RUN_DIR/logs/nginx.pid")"
  if kill -0 "$OLD_PID" 2>/dev/null; then
    kill -QUIT "$OLD_PID" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      kill -0 "$OLD_PID" 2>/dev/null || break
      sleep 0.2
    done
    echo "[openresty] previous instance stopped"
  fi
fi

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  if ! curl -sS -m 1 -o /dev/null "http://127.0.0.1:${HTTP_PORT}/" 2>/dev/null; then
    break
  fi
  sleep 0.3
done
if curl -sS -m 1 -o /dev/null "http://127.0.0.1:${HTTP_PORT}/" 2>/dev/null; then
  echo "[openresty] port ${HTTP_PORT} is already served by another instance" >&2
  echo "             stop it first, or pick another WR_HTTP_PORT" >&2
  exit 1
fi

# ---- redis -------------------------------------------------------------
if redis-cli -p "$REDIS_PORT" ping 2>/dev/null | grep -q PONG; then
  echo "[redis] already listening on $REDIS_PORT"
elif [ -f "$RUN_DIR/redis.pid" ] && kill -0 "$(cat "$RUN_DIR/redis.pid")" 2>/dev/null; then
  echo "[redis] already running (pid $(cat "$RUN_DIR/redis.pid"))"
else
  redis-server --port "$REDIS_PORT" --daemonize yes --dir "$RUN_DIR" \
    --pidfile "$RUN_DIR/redis.pid" --logfile "$RUN_DIR/logs/redis.log" --save '' 2>/dev/null || {
      echo "failed to start redis, see $RUN_DIR/logs/redis.log" >&2; exit 1; }
  echo "[redis] started on ${REDIS_PORT} (pid $(cat "$RUN_DIR/redis.pid"))"
fi

# ---- configuration -----------------------------------------------------
export WR_ENABLED="${WR_ENABLED:-true}"
export WR_MAX_ACTIVE="${WR_MAX_ACTIVE:-100}"
export WR_ADMIT_RATE="${WR_ADMIT_RATE:-10}"
export WR_BURST="${WR_BURST:-20}"
export WR_SESSION_TTL="${WR_SESSION_TTL:-300}"
export WR_PROMO_TTL="${WR_PROMO_TTL:-60}"
export WR_AVG_SESSION="${WR_AVG_SESSION:-300}"
export WR_MAX_QUEUE="${WR_MAX_QUEUE:-10000}"
export WR_QUEUE_TTL="${WR_QUEUE_TTL:-1800}"
export WR_FAIL_MODE="${WR_FAIL_MODE:-open}"
export WR_REDIS_HOST="${WR_REDIS_HOST:-127.0.0.1}"
export WR_REDIS_PORT="${WR_REDIS_PORT:-$REDIS_PORT}"
# NOTE: do not use ${WR_KEY_PREFIX:-wr:{wr}} here. bash 3.2 (the macOS
# default) appends a stray "}" to the default when the variable IS set,
# which silently moves every key into a different namespace.
if [ -z "${WR_KEY_PREFIX:-}" ]; then
  export WR_KEY_PREFIX='wr:{wr}'
else
  export WR_KEY_PREFIX="$WR_KEY_PREFIX"
fi
export WR_SID_COOKIE="${WR_SID_COOKIE:-wr_sid}"
export WR_POLL_MS="${WR_POLL_MS:-3000}"
export WR_BYPASS_HEADER="${WR_BYPASS_HEADER:-x-wr-bypass}"
export WR_BYPASS_SECRET="${WR_BYPASS_SECRET:-dev-secret}"
export WR_BYPASS_IPS="${WR_BYPASS_IPS:-}"
export WR_BYPASS_COOKIES="${WR_BYPASS_COOKIES:-}"
export WR_BYPASS_UA="${WR_BYPASS_UA:-}"
export WR_TRUST_XFF="${WR_TRUST_XFF:-false}"
export WR_SECURE_COOKIE="${WR_SECURE_COOKIE:-false}"
export WR_PAGE_TITLE="${WR_PAGE_TITLE:-正在排队}"

# ---- openresty ---------------------------------------------------------
if [ "${WR_EXEC:-0}" = "1" ]; then
  # replace this shell with nginx: the caller becomes the parent process, so
  # the instance can always be signalled (useful for scripted restarts)
  exec "$OPENRESTY" -p "$RUN_DIR" -c conf/nginx.conf -g 'daemon off;'
fi

"$OPENRESTY" -p "$RUN_DIR" -c conf/nginx.conf -g 'daemon off;' \
  >> "$RUN_DIR/logs/stdout.log" 2>&1 &

READY=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
  if curl -sS -m 1 -o /dev/null "http://127.0.0.1:${HTTP_PORT}/" 2>/dev/null; then
    READY=1
    break
  fi
  sleep 0.2
done

if [ "$READY" != "1" ]; then
  echo "[openresty] failed to start, last log lines:" >&2
  tail -20 "$RUN_DIR/logs/error.log" >&2 || true
  exit 1
fi

echo "[openresty] started on ${HTTP_PORT} (pid $(cat "$RUN_DIR/logs/nginx.pid" 2>/dev/null || echo '?'))"
echo
echo "edge     : http://127.0.0.1:${HTTP_PORT}"
echo "protected: http://127.0.0.1:${HTTP_PORT}/app/"
echo "status   : http://127.0.0.1:${HTTP_PORT}/_wr/status"
echo "health   : http://127.0.0.1:${HTTP_PORT}/__wr/health"
echo "run dir  : ${RUN_DIR}"
