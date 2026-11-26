#!/usr/bin/env bash
# End-to-end walkthrough of the visitor journey, with a mock origin that
# echoes what it actually received.
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTTP_PORT="${WR_HTTP_PORT:-8950}"
ORIGIN_PORT="${WR_ORIGIN_PORT:-8951}"
BASE="http://127.0.0.1:$HTTP_PORT"
TMP="$PROJECT_DIR/.run/demo"
mkdir -p "$TMP"

say() { printf '\n\033[1m%s\033[0m\n' "$1"; }

cleanup() {
  "$PROJECT_DIR/scripts/dev_down.sh" >/dev/null 2>&1
  [ -f "$TMP/origin.pid" ] && kill "$(cat "$TMP/origin.pid")" 2>/dev/null
  return 0
}
trap cleanup EXIT

python3 "$PROJECT_DIR/scripts/_mock_origin.py" "$ORIGIN_PORT" > "$TMP/origin.log" 2>&1 &
echo $! > "$TMP/origin.pid"
sleep 1

export WR_HTTP_PORT="$HTTP_PORT" WR_UPSTREAM_PORT="$ORIGIN_PORT" WR_MAX_ACTIVE=1
export WR_ADMIT_RATE=0 WR_KEY_PREFIX=wr:demo WR_EXEC=1
"$PROJECT_DIR/scripts/dev_up.sh" >/dev/null 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  curl -sS -m 1 -o /dev/null "$BASE/" 2>/dev/null && break
  sleep 0.2
done
perl -pi -e "s|proxy_pass http://127.0.0.1:[0-9]+;|proxy_pass http://127.0.0.1:${ORIGIN_PORT};|" \
  "$PROJECT_DIR/.run/conf/nginx.conf"
"$PROJECT_DIR/.run/openresty/nginx/sbin/nginx" -p "$PROJECT_DIR/.run" -c conf/nginx.conf -s reload 2>/dev/null
sleep 1

# start from a clean state
redis-cli -p "${WR_REDIS_PORT:-6399}" --scan --pattern 'wr:demo:*' | \
  xargs -r redis-cli -p "${WR_REDIS_PORT:-6399}" del >/dev/null 2>&1

say "1) first visit to the homepage -> passed through, slot taken"
curl -sS -D - -o /dev/null -c "$TMP/j1" "$BASE/" | tr -d '\r' | head -12
echo "   active slots: $(redis-cli -p "${WR_REDIS_PORT:-6399}" zcard 'wr:demo:sessions')"

say "2) first visit to a deep page while the slot is taken -> queued"
curl -sS -D - -o /dev/null -c "$TMP/j2" "$BASE/product/123?a=1&b=2" | tr -d '\r' | grep -iE '^HTTP|^location|^set-cookie'
echo "   queued: $(redis-cli -p "${WR_REDIS_PORT:-6399}" zcard 'wr:demo:queue')"

say "3) the waiting room page knows where to send the visitor back to"
curl -s -b "$TMP/j2" "$BASE/_wr/waiting-room?u=%2Fproduct%2F123%3Fa%3D1%26b%3D2" \
  | grep -o 'window.__WR__ = {[^}]*}' | head -1

say "4) the slot is released -> the queued visitor is promoted automatically"
curl -s -o /dev/null -b "$TMP/j1" "$BASE/_wr/release"
curl -s -b "$TMP/j2" "$BASE/_wr/status?u=%2Fproduct%2F123%3Fa%3D1%26b%3D2"
echo

say "5) the visitor lands on the page he originally asked for"
curl -sS -b "$TMP/j2" "$BASE/product/123?a=1&b=2"
