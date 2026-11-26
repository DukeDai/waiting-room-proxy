#!/usr/bin/env bash
# End-to-end functional tests against a running waiting-room edge.
# Each scenario restarts the service with its own configuration, so the
# assertions are deterministic.
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTTP_PORT="${WR_HTTP_PORT:-8080}"
REDIS_PORT="${WR_REDIS_PORT:-6399}"
DEAD_REDIS_PORT="${WR_DEAD_REDIS_PORT:-6499}"
BASE="http://127.0.0.1:$HTTP_PORT"
R="redis-cli -p $REDIS_PORT"
# bash 3.2 appends a stray "}" to ${VAR:-default} when VAR is set,
# so the default is spelled out separately
if [ -z "${WR_KEY_PREFIX:-}" ]; then
  PREFIX='wr:{wr}'
else
  PREFIX="$WR_KEY_PREFIX"
fi
# keep the cookie jars inside the workspace: some sandboxes block writes
# to /tmp, and curl silently refuses to save cookies it cannot write
TMP="${WR_TEST_TMP:-$PROJECT_DIR/.run/testtmp}"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

check() { # name expected actual
  if [ "$2" = "$3" ]; then
    printf '  \033[32mPASS\033[0m %-50s %s\n' "$1" "$3"
    PASS=$((PASS + 1))
  else
    printf '  \033[31mFAIL\033[0m %-50s expected=%s actual=%s\n' "$1" "$2" "$3"
    FAIL=$((FAIL + 1))
  fi
}

not_contains() { # name needle haystack
  if printf '%s' "$3" | grep -q -- "$2"; then
    printf '  \033[31mFAIL\033[0m %-50s (found %s)\n' "$1" "$2"
    FAIL=$((FAIL + 1))
  else
    printf '  \033[32mPASS\033[0m %-50s\n' "$1"
    PASS=$((PASS + 1))
  fi
}

contains() { # name needle haystack
  if printf '%s' "$3" | grep -q -- "$2"; then
    printf '  \033[32mPASS\033[0m %-50s\n' "$1"
    PASS=$((PASS + 1))
  else
    printf '  \033[31mFAIL\033[0m %-50s (missing %s)\n' "$1" "$2"
    FAIL=$((FAIL + 1))
  fi
}

jget() { python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get(sys.argv[1],""))' "$1"; }

restart() { # env assignments as arguments
  "$PROJECT_DIR/scripts/dev_down.sh" >/dev/null 2>&1
  env "$@" WR_EXEC=1 "$PROJECT_DIR/scripts/dev_up.sh" \
    >> "$PROJECT_DIR/.run/logs/stdout.log" 2>&1 &
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    if curl -sS -m 1 -o /dev/null "$BASE/" 2>/dev/null; then return 0; fi
    sleep 0.2
  done
  echo "  !! service did not come up on $BASE" >&2
  return 1
}

cleanup() { "$PROJECT_DIR/scripts/dev_down.sh" >/dev/null 2>&1; }
trap cleanup EXIT

flush() { $R --scan --pattern "$PREFIX:*" | xargs -r $R del >/dev/null 2>&1; }

active_count() { $R zcard "$PREFIX:sessions"; }
queued_count() { $R zcard "$PREFIX:queue"; }

code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
sid_of() { awk '/wr_sid/{print $7}' "$1" | tail -1; }

echo "waiting-room functional tests  (edge $BASE)"
echo

# ---------------------------------------------------------------------------
echo "[A1] bypass header"
restart WR_MAX_ACTIVE=2 WR_BYPASS_SECRET=dev-secret WR_BYPASS_HEADER=x-wr-bypass
flush
c=$(code -H "x-wr-bypass: dev-secret" "$BASE/app/")
check "bypass request -> 200" "200" "$c"
check "bypass consumes no slot" "0" "$(active_count)"
c=$(code "$BASE/app/")
check "normal request -> 200" "200" "$c"
check "normal request takes a slot" "1" "$(active_count)"
echo

# ---------------------------------------------------------------------------
echo "[A2/A3] capacity gate"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0
flush
c=$(code -c "$TMP/c1" "$BASE/app/")
check "first visitor admitted" "200" "$c"
c=$(code -c "$TMP/c2" "$BASE/app/")
check "second visitor queued (302)" "302" "$c"
loc=$(curl -s -D - -o /dev/null -b "$TMP/c2" -c "$TMP/c2" "$BASE/app/" | tr -d '\r' | awk '/^Location:/{print $2}')
contains "redirect goes to waiting room" "/_wr/waiting-room" "$loc"
check "one active session" "1" "$(active_count)"
check "one queued visitor" "1" "$(queued_count)"
echo

# ---------------------------------------------------------------------------
echo "[A4] status endpoint"
body=$(curl -s -b "$TMP/c2" "$BASE/_wr/status")
check "state is queued" "queued" "$(printf '%s' "$body" | jget state)"
check "position is 1" "1" "$(printf '%s' "$body" | jget position)"
check "eta is numeric" "yes" "$(printf '%s' "$body" | jget eta | grep -qE '^[0-9]+$' && echo yes || echo no)"
check "max_active reported" "1" "$(printf '%s' "$body" | jget max_active)"
echo

# ---------------------------------------------------------------------------
echo "[A5] release promotes the head of the queue"
body=$(curl -s -b "$TMP/c1" -c "$TMP/c1" "$BASE/_wr/release")
check "release ok" "True" "$(printf '%s' "$body" | jget released)"
body=$(curl -s -b "$TMP/c2" "$BASE/_wr/status")
check "queued visitor is now admitted" "True" "$(printf '%s' "$body" | jget admitted)"
check "queue drained" "0" "$(queued_count)"
echo

# ---------------------------------------------------------------------------
echo "[A6] FIFO ordering"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0
flush
curl -s -o /dev/null -c "$TMP/f0" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/f1" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/f2" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/f3" "$BASE/app/"
p1=$(curl -s -b "$TMP/f1" "$BASE/_wr/status" | jget position)
p2=$(curl -s -b "$TMP/f2" "$BASE/_wr/status" | jget position)
p3=$(curl -s -b "$TMP/f3" "$BASE/_wr/status" | jget position)
check "first queued position" "1" "$p1"
check "second queued position" "2" "$p2"
check "third queued position" "3" "$p3"
echo

# ---------------------------------------------------------------------------
echo "[A7] admission rate limit"
restart WR_MAX_ACTIVE=10 WR_ADMIT_RATE=1 WR_BURST=1
flush
c=$(code -c "$TMP/r1" "$BASE/app/")
check "first visitor admitted" "200" "$c"
c=$(code -c "$TMP/r2" "$BASE/app/")
check "second visitor rate limited" "302" "$c"
sleep 1.3
c=$(code -b "$TMP/r2" "$BASE/app/")
check "second visitor admitted after 1.3s" "200" "$c"
echo

# ---------------------------------------------------------------------------
echo "[A8] concurrency never exceeds max_active"
restart WR_MAX_ACTIVE=5 WR_ADMIT_RATE=0
flush
seq 1 40 | xargs -P 20 -I{} curl -s -o /dev/null -w '%{http_code}\n' "$BASE/app/" > "$TMP/codes"
ok=$(grep -c '^200$' "$TMP/codes")
queued=$(grep -c '^302$' "$TMP/codes")
check "admitted <= max_active" "yes" "$([ "$ok" -le 5 ] && echo yes || echo no)"
check "active <= max_active" "yes" "$([ "$(active_count)" -le 5 ] && echo yes || echo no)"
check "every request answered" "40" "$((ok + queued))"
echo "       admitted=$ok queued=$queued active=$(active_count)"
echo

# ---------------------------------------------------------------------------
echo "[A9] lease expiry releases the slot"
restart WR_MAX_ACTIVE=2 WR_ADMIT_RATE=0 WR_SESSION_TTL=2
flush
curl -s -o /dev/null -c "$TMP/t1" "$BASE/app/"
check "slot taken" "1" "$(active_count)"
sleep 7
check "slot reclaimed after ttl" "0" "$(active_count)"
echo

# ---------------------------------------------------------------------------
echo "[A10] heartbeat renews the lease (only when half of it is left)"
restart WR_MAX_ACTIVE=2 WR_ADMIT_RATE=0 WR_SESSION_TTL=4
flush
curl -s -o /dev/null -c "$TMP/h1" "$BASE/app/"
SID="$(sid_of "$TMP/h1")"
before=$($R zscore "$PREFIX:sessions" "$SID")
sleep 1
body=$(curl -s -b "$TMP/h1" -X POST "$BASE/_wr/heartbeat")
check "heartbeat ok" "True" "$(printf '%s' "$body" | jget ok)"
mid=$($R zscore "$PREFIX:sessions" "$SID")
check "fresh lease not extended" "yes" "$([ "$before" = "$mid" ] && echo yes || echo no)"
sleep 2
body=$(curl -s -b "$TMP/h1" -X POST "$BASE/_wr/heartbeat")
after=$($R zscore "$PREFIX:sessions" "$SID")
if [ "${after:-0}" -gt "${mid:-0}" ]; then RES=yes; else RES=no; fi
check "lease pushed forward" "yes" "$RES"
echo

# ---------------------------------------------------------------------------
echo "[A11] redis outage"
restart WR_MAX_ACTIVE=2 WR_FAIL_MODE=open WR_REDIS_PORT="$DEAD_REDIS_PORT"
c=$(code "$BASE/app/")
check "fail-open keeps the site up" "200" "$c"
c=$(code "$BASE/__wr/health")
check "health reports degraded" "503" "$c"
restart WR_MAX_ACTIVE=2 WR_FAIL_MODE=closed WR_REDIS_PORT="$DEAD_REDIS_PORT"
c=$(code "$BASE/app/")
check "fail-closed returns 503" "503" "$c"
echo

# ---------------------------------------------------------------------------
echo "[A12] no open redirect"
restart WR_MAX_ACTIVE=2
flush
loc=$(curl -s -D - -o /dev/null "$BASE/_wr/waiting-room?u=//evil.com/x" | tr -d '\r' | awk '/^Location:/{print $2}')
case "$loc" in
  //*|*://*) REDIR=yes ;;
  *)         REDIR=no ;;
esac
check "no protocol-relative redirect" "no" "$REDIR"
loc=$(curl -s -D - -o /dev/null "$BASE/_wr/waiting-room?u=%2Fapp%2F" | tr -d '\r' | awk '/^Location:/{print $2}')
check "relative target kept" "/app/" "$loc"
loc=$(curl -s -D - -o /dev/null "$BASE/_wr/waiting-room?u=https%3A%2F%2Fevil.com%2Fx" | tr -d '\r' | awk '/^Location:/{print $2}')
case "$loc" in
  //*|*://*) REDIR=yes ;;
  *)         REDIR=no ;;
esac
check "no absolute-url redirect" "no" "$REDIR"
echo

echo "[A16] adaptive polling interval"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0 WR_POLL_MIN_MS=1000 WR_POLL_MAX_MS=10000 || exit 1
flush
curl -s -o /dev/null -c "$TMP/p0" "$BASE/app/"
for i in 1 2 3 4 5; do curl -s -o /dev/null -c "$TMP/p$i" "$BASE/app/"; done
p1=$(curl -s -b "$TMP/p1" "$BASE/_wr/status" | jget poll_ms)
p3=$(curl -s -b "$TMP/p3" "$BASE/_wr/status" | jget poll_ms)
p5=$(curl -s -b "$TMP/p5" "$BASE/_wr/status" | jget poll_ms)
check "head of queue polls fast"   "1000"  "$p1"
check "middle of queue in between" "yes"  "$([ "$p3" -gt "$p1" ] && [ "$p3" -lt "$p5" ] && echo yes || echo no)"
check "tail of queue polls slow"   "10000" "$p5"
echo

echo "[A17] heartbeat keeps the slot, timeout drops it"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0 WR_HEARTBEAT_TIMEOUT=3 WR_HEARTBEAT_INTERVAL=1 || exit 1
flush
curl -s -o /dev/null -c "$TMP/hb0" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/hb1" "$BASE/app/"
check "one visitor queued"          "1"     "$(queued_count)"
body=$(curl -s -b "$TMP/hb1" -X POST "$BASE/_wr/heartbeat")
check "heartbeat accepted"          "True"  "$(printf '%s' "$body" | jget ok)"
check "still queued after hb"       "1"     "$(queued_count)"
sleep 4
body=$(curl -s -b "$TMP/hb1" "$BASE/_wr/status")
check "dropped after hb timeout"    "expired" "$(printf '%s' "$body" | jget state)"
check "queue cleaned up"            "0"     "$(queued_count)"
echo

echo "[A18] closing the page leaves the queue"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0 || exit 1
flush
curl -s -o /dev/null -c "$TMP/cl0" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/cl1" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/cl2" "$BASE/app/"
check "two visitors queued"         "2"     "$(queued_count)"
body=$(curl -s -b "$TMP/cl1" -X POST "$BASE/_wr/release")
check "release accepted"            "True"  "$(printf '%s' "$body" | jget released)"
check "queue shrank by one"         "1"     "$(queued_count)"
body=$(curl -s -b "$TMP/cl1" "$BASE/_wr/status")
check "released visitor is gone"    "expired" "$(printf '%s' "$body" | jget state)"
echo

echo "[A19] seckill capacity (max_active=10000)"
restart WR_MAX_ACTIVE=10000 WR_ADMIT_RATE=0 WR_MAX_QUEUE=200000 WR_PROMOTE_BATCH=500 || exit 1
flush
seq 1 200 | xargs -P 40 -I{} curl -s -o /dev/null -w '%{http_code}\n' "$BASE/app/" > "$TMP/sec"
ok=$(grep -c '^200$' "$TMP/sec")
q=$(grep -c '^302$' "$TMP/sec")
check "all 200 visitors admitted"   "200"   "$ok"
check "nobody queued"               "0"     "$q"
check "active sessions"             "200"   "$(active_count)"
stats=$(curl -s "$BASE/__wr/stats")
check "stats report max_active"     "10000" "$(printf '%s' "$stats" | jget max_active)"
check "stats report promote batch" "500"   "$(printf '%s' "$stats" | jget promote_batch)"
echo

echo "[A21] a tab that keeps talking keeps its slot"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0 WR_HEARTBEAT_TIMEOUT=3 || exit 1
flush
curl -s -o /dev/null -c "$TMP/ka0" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/ka1" "$BASE/app/"
check "one visitor queued"           "1"      "$(queued_count)"
for i in 1 2 3 4 5 6 7 8; do
  sleep 1
  curl -s -o /dev/null -b "$TMP/ka1" -X POST "$BASE/_wr/heartbeat"
done
body=$(curl -s -b "$TMP/ka1" "$BASE/_wr/status")
check "still queued while tab talks" "queued" "$(printf '%s' "$body" | jget state)"
check "slot kept across 8s"         "1"      "$(queued_count)"
sleep 4
body=$(curl -s -b "$TMP/ka1" "$BASE/_wr/status")
check "dropped once silent"          "expired" "$(printf '%s' "$body" | jget state)"
check "queue cleaned"                "0"      "$(queued_count)"
echo

echo "[A22] business pages renew the slot; the cookie is only re-issued when the lease moves"
restart WR_MAX_ACTIVE=5 WR_ADMIT_RATE=0 WR_SESSION_TTL=6 || exit 1
flush
curl -s -o /dev/null -c "$TMP/k1" "$BASE/app/"
SID="$(sid_of "$TMP/k1")"
e1=$($R zscore "$PREFIX:sessions" "$SID")
check "lease set on admission"      "yes"    "$([ -n "$e1" ] && echo yes || echo no)"
sleep 2
hdrs=$(curl -s -D - -o /dev/null -b "$TMP/k1" "$BASE/product/42")
check "business path is gated too"  "200"    "$(printf '%s' "$hdrs" | head -1 | awk '{print $2}')"
check "no cookie while lease fresh" "no"     "$(printf '%s' "$hdrs" | grep -q 'Set-Cookie: wr_sid=' && echo yes || echo no)"
e2=$($R zscore "$PREFIX:sessions" "$SID")
check "lease untouched for now"     "yes"    "$([ "$e1" = "$e2" ] && echo yes || echo no)"
sleep 2
hdrs=$(curl -s -D - -o /dev/null -b "$TMP/k1" "$BASE/product/42")
check "cookie re-issued on renewal" "yes"   "$(printf '%s' "$hdrs" | grep -q 'Set-Cookie: wr_sid=' && echo yes || echo no)"
e3=$($R zscore "$PREFIX:sessions" "$SID")
check "lease extended"               "yes"    "$([ "$e3" -gt "$e2" ] && echo yes || echo no)"
echo

echo "[A23] the keepalive endpoint renews an admitted session"
restart WR_MAX_ACTIVE=5 WR_ADMIT_RATE=0 WR_SESSION_TTL=6 || exit 1
flush
curl -s -o /dev/null -c "$TMP/k2" "$BASE/app/"
SID2="$(sid_of "$TMP/k2")"
f1=$($R zscore "$PREFIX:sessions" "$SID2")
sleep 2
curl -s -o /dev/null -b "$TMP/k2" -X POST "$BASE/_wr/heartbeat"
f2=$($R zscore "$PREFIX:sessions" "$SID2")
check "fresh lease not extended yet" "yes"   "$([ "$f1" = "$f2" ] && echo yes || echo no)"
sleep 2
body=$(curl -s -b "$TMP/k2" -X POST "$BASE/_wr/heartbeat")
check "keepalive reports ok"         "True"  "$(printf '%s' "$body" | jget ok)"
f3=$($R zscore "$PREFIX:sessions" "$SID2")
check "lease extended by keepalive"  "yes"   "$([ "$f3" -gt "$f2" ] && echo yes || echo no)"
echo

echo "[A24] the first hit keeps the original URL"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0 || exit 1
flush
check "root path passes through"    "200"  "$(code "$BASE/")"
check "root path took a slot"       "1"    "$(active_count)"
hdrs=$(curl -sS -D - -o /dev/null -c "$TMP/e1" "$BASE/product/123?a=1&b=2")
check "deep path is queued"         "302"  "$(printf '%s' "$hdrs" | head -1 | awk '{print $2}')"
loc=$(printf '%s' "$hdrs" | tr -d '\r' | awk '/^Location:/{print $2}')
decoded=$(python3 -c "import sys,urllib.parse;print(urllib.parse.unquote(sys.argv[1]))" "$loc")
contains "redirect keeps the path"  "/product/123" "$decoded"
contains "redirect keeps the query" "a=1"         "$decoded"
html=$(curl -s -b "$TMP/e1" "$BASE/_wr/waiting-room?u=%2Fproduct%2F123%3Fa%3D1%26b%3D2")
target=$(printf '%s' "$html" | python3 -c "
import sys,re,json
h = sys.stdin.read()
m = re.search(r'window\.__WR__ = (\{.*?\});', h, re.S)
print(json.loads(m.group(1)).get('target', '') if m else '')
")
check "page targets the original url" "/product/123?a=1&b=2" "$target"
body=$(curl -s -b "$TMP/e1" "$BASE/_wr/status?u=%2Fproduct%2F123%3Fa%3D1%26b%3D2")
check "status targets the original url" "/product/123?a=1&b=2" "$(printf '%s' "$body" | jget target)"
echo

echo "[A25] after admission the visitor lands on the page he asked for"
restart WR_MAX_ACTIVE=1 WR_ADMIT_RATE=0 || exit 1
flush
curl -s -o /dev/null -c "$TMP/e2" "$BASE/app/"
curl -s -o /dev/null -c "$TMP/e3" "$BASE/checkout/42?sku=7"
check "second visitor queued"        "1"      "$(queued_count)"
curl -s -o /dev/null -b "$TMP/e2" "$BASE/_wr/release"
body=$(curl -s -b "$TMP/e3" "$BASE/_wr/status?u=%2Fcheckout%2F42%3Fsku%3D7")
check "queued visitor admitted"     "True"   "$(printf '%s' "$body" | jget admitted)"
check "lands on the requested page" "/checkout/42?sku=7" "$(printf '%s' "$body" | jget target)"
echo

echo "-------------------------------------------"
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
