#!/usr/bin/env bash
# Token propagation test: the waiting room sits in front of a real origin.
#
#   request direction : browser cookie -> nginx -> origin (X-WR-Session)
#   response direction: nginx injects X-WR-Session, the origin's own
#                       Set-Cookie survives next to it
#   next request      : the browser sends both cookies back
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTTP_PORT="${WR_HTTP_PORT:-8900}"
ORIGIN_PORT="${WR_ORIGIN_PORT:-8901}"
BASE="http://127.0.0.1:$HTTP_PORT"
TMP="$PROJECT_DIR/.run/tokentest"
mkdir -p "$TMP"

PASS=0
FAIL=0
check() {
  if [ "$2" = "$3" ]; then
    printf '  \033[32mPASS\033[0m %-52s %s\n' "$1" "$3"
    PASS=$((PASS + 1))
  else
    printf '  \033[31mFAIL\033[0m %-52s expected=%s actual=%s\n' "$1" "$2" "$3"
    FAIL=$((FAIL + 1))
  fi
}
contains() {
  if printf '%s' "$3" | grep -q -- "$2"; then
    printf '  \033[32mPASS\033[0m %-52s\n' "$1"
    PASS=$((PASS + 1))
  else
    printf '  \033[31mFAIL\033[0m %-52s (missing %s)\n' "$1" "$2"
    FAIL=$((FAIL + 1))
  fi
}

cleanup() {
  "$PROJECT_DIR/scripts/dev_down.sh" >/dev/null 2>&1
  [ -f "$TMP/origin.pid" ] && kill "$(cat "$TMP/origin.pid")" 2>/dev/null
  return 0
}
trap cleanup EXIT

echo "token propagation test (edge $BASE -> mock origin $ORIGIN_PORT)"

python3 "$PROJECT_DIR/scripts/_mock_origin.py" "$ORIGIN_PORT" > "$TMP/origin.log" 2>&1 &
echo $! > "$TMP/origin.pid"
sleep 1

start_edge() {
  "$PROJECT_DIR/scripts/dev_down.sh" >/dev/null 2>&1
  # make sure the port is really free, otherwise we would silently talk to
  # a leftover instance from an earlier run
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    curl -sS -m 1 -o /dev/null "$BASE/" 2>/dev/null || break
    sleep 0.3
  done
  if curl -sS -m 1 -o /dev/null "$BASE/" 2>/dev/null; then
    echo "  !! port $HTTP_PORT is still served by a leftover instance" >&2
    return 1
  fi
  env WR_HTTP_PORT="$HTTP_PORT" WR_UPSTREAM_PORT="$ORIGIN_PORT" WR_MAX_ACTIVE=5 \
      WR_SECURE_COOKIE=false WR_SAME_SITE="$SAME_SITE" WR_EXEC=1 \
      "$PROJECT_DIR/scripts/dev_up.sh" >> "$PROJECT_DIR/.run/logs/stdout.log" 2>&1 &
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
    if curl -sS -m 1 -o /dev/null "$BASE/" 2>/dev/null; then break; fi
    sleep 0.2
  done
  # point the edge at the mock origin instead of the built-in demo upstream
  perl -pi -e "s|proxy_pass http://127.0.0.1:[0-9]+;|proxy_pass http://127.0.0.1:${ORIGIN_PORT};|" \
    "$PROJECT_DIR/.run/conf/nginx.conf"
  "$PROJECT_DIR/.run/openresty/nginx/sbin/nginx" -p "$PROJECT_DIR/.run" -c conf/nginx.conf -s reload 2>/dev/null
  sleep 1
}

SAME_SITE="${WR_SAME_SITE:-Lax}"

# start from a clean state: leftover sessions from earlier runs would fill
# the admission slots and every visitor would be queued
KEY_PREFIX="wr:token"
redis-cli -p "${WR_REDIS_PORT:-6399}" --scan --pattern "${KEY_PREFIX}:*" | \
  xargs -r redis-cli -p "${WR_REDIS_PORT:-6399}" del >/dev/null 2>&1
export WR_KEY_PREFIX="$KEY_PREFIX"

start_edge

echo "  edge stats: $(curl -sS -m 2 "$BASE/__wr/stats")"
echo "  redis wr:token sessions=$(redis-cli -p "${WR_REDIS_PORT:-6399}" zcard 'wr:token:sessions') queue=$(redis-cli -p "${WR_REDIS_PORT:-6399}" zcard 'wr:token:queue')"
echo
echo "[T1] admission response carries both cookies"
hdrs=$(curl -sS -D - -o "$TMP/body1" -c "$TMP/jar" "$BASE/app/")
check "http 200"                    "200" "$(printf '%s' "$hdrs" | head -1 | awk '{print $2}')"
contains "edge set the admission cookie" "Set-Cookie: wr_sid=" "$hdrs"
contains "origin cookie survived"        "Set-Cookie: up_sid=" "$hdrs"
contains "token exposed in response"     "X-WR-Session:"       "$hdrs"
contains "admitted flag in response"     "X-WR-Admitted: 1"    "$hdrs"
SID=$(printf '%s' "$hdrs" | tr -d '\r' | awk '/^Set-Cookie: wr_sid=/{print $2}' | cut -d';' -f1 | cut -d= -f2)
check "same-site policy applied"      "SameSite=$SAME_SITE" "$(printf '%s' "$hdrs" | grep -o 'SameSite=[A-Za-z]*' | head -1)"

echo
echo "[T2] the origin receives the token on the next request"
body=$(curl -sS -b "$TMP/jar" "$BASE/app/")
printf '%s\n' "$body" > "$TMP/body2"
check "origin got X-WR-Session"      "$SID" "$(printf '%s' "$body" | sed -n 's/^x-wr-session=//p')"
contains "origin got both cookies"   "up_sid=upstream-abc" "$(printf '%s' "$body" | grep '^cookie=')"
contains "origin got the wr cookie"  "wr_sid=$SID" "$(printf '%s' "$body" | grep '^cookie=')"

echo
echo "[T3] SameSite=None implies Secure"
SAME_SITE=None
start_edge || { echo "edge did not start cleanly"; exit 1; }
hdrs=$(curl -sS -D - -o /dev/null "$BASE/app/")
contains "SameSite=None present" "SameSite=None" "$hdrs"
contains "Secure added automatically" "Secure" "$hdrs"
SAME_SITE=Lax

echo
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
