#!/usr/bin/env bash
# Unit tests for the Redis-side waiting-room engine (no nginx involved).
# The engine is a pure function of (state, argv); time is injected, so the
# tests are deterministic and do not sleep.
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$PROJECT_DIR/conf/lua/wr/engine.script.lua"
REDIS_PORT="${WR_REDIS_PORT:-6399}"
R="redis-cli -p $REDIS_PORT"

PASS=0
FAIL=0
NOW=1700000000000

check() { # name expected actual
  if [ "$2" = "$3" ]; then
    printf '  \033[32mPASS\033[0m %-52s %s\n' "$1" "$3"
    PASS=$((PASS + 1))
  else
    printf '  \033[31mFAIL\033[0m %-52s expected=%s actual=%s\n' "$1" "$2" "$3"
    FAIL=$((FAIL + 1))
  fi
}

# ev <prefix> <now> <cmd> <sid> [max_active] [rate] [burst] [ttl_ms] [promo_ms] [avg_ms] [max_queue] [queue_ttl] [bind_ip] [ip]
ev() {
  local ip="${14:-1.2.3.4}"
  local p="$1" now="$2" cmd="$3" sid="$4"
  local max_active="${5:-2}" rate="${6:-0}" burst="${7:-10}"
  local ttl="${8:-300000}" promo="${9:-60000}" avg="${10:-300000}"
  local maxq="${11:-1000}" qttl="${12:-1800000}" bind="${13:-0}"
  local hbto="${15:-30000}" reapb="${16:-1000}" promb="${17:-500}"
  $R --eval "$SCRIPT" "$p:sessions" "$p:queue" "$p:seq" "$p:bucket" "$p:queue_ts" "$p:queue_hb" , \
    "$cmd" "$now" "$sid" "$ttl" "$promo" "$max_active" "$rate" "$burst" "$avg" "$p" "$ip" "ua" "$maxq" "$qttl" "$bind" "$hbto" "$reapb" "$promb"
}

f() { echo "$1" | sed -n "${2}p" | tr -d '\r'; }

flush_p() { $R --scan --pattern "$1:*" | xargs -r $R del >/dev/null 2>&1; }

echo "waiting-room engine unit tests  (redis port $REDIS_PORT)"
echo

# ---------------------------------------------------------------- capacity
P="t{cap}"
flush_p "$P"
echo "[capacity + FIFO + release]"
out=$(ev "$P" "$NOW" admit A 2)
check "A admitted"                 "admitted" "$(f "$out" 1)"
check "active after A"             "1"       "$(f "$out" 2)"
out=$(ev "$P" "$NOW" admit B 2)
check "B admitted"                 "admitted" "$(f "$out" 1)"
check "active after B"             "2"       "$(f "$out" 2)"
out=$(ev "$P" "$NOW" admit C 2)
check "C queued (capacity full)"  "queued"  "$(f "$out" 1)"
check "C position ahead = 0"       "0"       "$(f "$out" 3)"
out=$(ev "$P" "$NOW" admit D 2)
check "D queued"                   "queued"  "$(f "$out" 1)"
check "D position ahead = 1"       "1"       "$(f "$out" 3)"
out=$(ev "$P" "$NOW" poll C 2)
check "C poll while full"          "queued"  "$(f "$out" 1)"
check "C still ahead = 0"          "0"       "$(f "$out" 3)"
out=$(ev "$P" "$NOW" release B 2)
check "B released"                 "released" "$(f "$out" 1)"
check "release promoted 1 head"    "1"       "$(f "$out" 3)"
check "active back to 2"           "2"       "$(f "$out" 2)"
out=$(ev "$P" "$NOW" poll C 2)
check "C promoted to admitted"     "admitted" "$(f "$out" 1)"
out=$(ev "$P" "$NOW" poll D 2)
check "D still queued"             "queued"  "$(f "$out" 1)"
check "D now ahead = 0"            "0"       "$(f "$out" 3)"
out=$(ev "$P" "$NOW" release C 2)
check "release promotes D too"     "1"       "$(f "$out" 3)"
out=$($R zscore "$P:queue" D)
check "D removed from queue zset"  ""        "$out"
echo

# ------------------------------------------------------------- rate limit
P="t{rate}"
flush_p "$P"
echo "[token bucket]"
out=$(ev "$P" "$NOW" admit R1 10 1 1 300000 60000 300000)
check "R1 admitted (1 token)"      "admitted" "$(f "$out" 1)"
out=$(ev "$P" "$NOW" admit R2 10 1 1 300000 60000 300000)
check "R2 blocked by rate limit"   "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$((NOW + 1100))" admit R2 10 1 1 300000 60000 300000)
check "R2 admitted after 1.1s"     "admitted" "$(f "$out" 1)"
echo

# ------------------------------------------------------------ ttl / reap
P="t{ttl}"
flush_p "$P"
echo "[lease expiry]"
out=$(ev "$P" "$NOW" admit T1 5 0 10 1000 60000 300000)
check "T1 admitted"                "admitted" "$(f "$out" 1)"
out=$(ev "$P" "$((NOW + 1500))" admit T2 5 0 10 1000 60000 300000)
check "expired lease reclaimed"    "admitted" "$(f "$out" 1)"
check "active stays 1"             "1"       "$(f "$out" 2)"
out=$(ev "$P" "$((NOW + 1500))" poll T1 5 0 10 1000 60000 300000)
check "T1 no longer valid"         "expired" "$(f "$out" 1)"
echo

# ------------------------------------------------------------- renew
P="t{renew}"
flush_p "$P"
echo "[renew / heartbeat]"
out=$(ev "$P" "$NOW" admit N1 5 0 10 300000 60000 300000)
check "N1 admitted"                "admitted" "$(f "$out" 1)"
out=$(ev "$P" "$NOW" renew N1 5 0 10 300000 60000 300000)
check "renew on live session"      "ok"       "$(f "$out" 1)"
out=$(ev "$P" "$NOW" renew NOPE 5 0 10 300000 60000 300000)
check "renew on unknown session"   "missing"  "$(f "$out" 1)"
echo

# ------------------------------------------------------------- eta
P="t{eta}"
flush_p "$P"
echo "[eta estimate]"
out=$(ev "$P" "$NOW" admit E0 1 1 10 300000 60000 300000)
out=$(ev "$P" "$NOW" admit E1 1 1 10 300000 60000 300000)
out=$(ev "$P" "$NOW" admit E2 1 1 10 300000 60000 300000)
check "E2 queued"                  "queued"   "$(f "$out" 1)"
check "E2 ahead = 1"               "1"        "$(f "$out" 3)"
check "eta = max(1/1, 1*300/1)=300" "300"   "$(f "$out" 4)"
echo

# ------------------------------------------------------------- queue full
P="t{qfull}"
flush_p "$P"
echo "[queue limit]"
out=$(ev "$P" "$NOW" admit Q1 0 0 10 300000 60000 300000 2 1800000)
check "Q1 queued"                  "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$NOW" admit Q2 0 0 10 300000 60000 300000 2 1800000)
check "Q2 queued"                  "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$NOW" admit Q3 0 0 10 300000 60000 300000 2 1800000)
check "Q3 rejected (queue full)"   "queue_full" "$(f "$out" 1)"
echo

# ------------------------------------------------------------- queue ttl
P="t{qttl}"
flush_p "$P"
echo "[queue entry expiry]"
out=$(ev "$P" "$NOW" admit Z1 0 0 10 300000 60000 300000 100 60000)
check "Z1 queued"                  "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$((NOW + 70000))" poll Z1 0 0 10 300000 60000 300000 100 60000)
check "Z1 queue entry expired"     "expired"  "$(f "$out" 1)"
echo

# ------------------------------------------------------------- ip binding
P="t{bind}"
flush_p "$P"
echo "[ip binding]"
out=$(ev "$P" "$NOW" admit B1 5 0 10 300000 60000 300000 1000 1800000 1 1.2.3.4)
check "B1 admitted"                "admitted" "$(f "$out" 1)"
out=$(ev "$P" "$NOW" renew B1 5 0 10 300000 60000 300000 1000 1800000 1 9.9.9.9)
check "renew from other ip denied" "ip_mismatch" "$(f "$out" 1)"
out=$(ev "$P" "$NOW" renew B1 5 0 10 300000 60000 300000 1000 1800000 1 1.2.3.4)
check "renew from same ip ok"      "ok"       "$(f "$out" 1)"
out=$(ev "$P" "$NOW" admit B2 5 0 10 300000 60000 300000 1000 1800000 0 9.9.9.9)
check "binding off: other ip ok"   "admitted" "$(f "$out" 1)"
echo

# ------------------------------------------- grant keeps the queued ip
P="t{grantip}"
flush_p "$P"
echo "[promotion keeps the original ip]"
out=$(ev "$P" "$NOW" admit G1 1 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4)
check "G1 admitted"                "admitted" "$(f "$out" 1)"
out=$(ev "$P" "$NOW" admit G2 1 0 10 300000 60000 300000 1000 1800000 0 9.9.9.9)
check "G2 queued"                  "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$NOW" release G1 1 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4)
check "release promoted G2"        "1"        "$(f "$out" 3)"
out=$(ev "$P" "$NOW" renew G2 1 0 10 300000 60000 300000 1000 1800000 1 9.9.9.9)
check "G2 keeps its own ip"        "ok"       "$(f "$out" 1)"
out=$(ev "$P" "$NOW" renew G2 1 0 10 300000 60000 300000 1000 1800000 1 1.2.3.4)
check "G2 rejected from other ip"  "ip_mismatch" "$(f "$out" 1)"
echo

# ------------------------------------------- poll promotes other heads
P="t{prom2}"
flush_p "$P"
echo "[poll fills free slots for other heads]"
out=$(ev "$P" "$NOW" admit A 3 0 10 1000 60000 300000 1000 1800000 0 1.1.1.1)
check "A admitted"                 "admitted" "$(f "$out" 1)"
ev "$P" "$NOW" admit B 3 0 10 1000 60000 300000 1000 1800000 0 2.2.2.2 >/dev/null
ev "$P" "$NOW" admit C 3 0 10 1000 60000 300000 1000 1800000 0 3.3.3.3 >/dev/null
ev "$P" "$NOW" admit D 3 0 10 1000 60000 300000 1000 1800000 0 4.4.4.4 >/dev/null
ev "$P" "$NOW" admit E 3 0 10 1000 60000 300000 1000 1800000 0 5.5.5.5 >/dev/null
ev "$P" "$NOW" admit F 3 0 10 1000 60000 300000 1000 1800000 0 6.6.6.6 >/dev/null
out=$(ev "$P" "$NOW" admit G 3 0 10 1000 60000 300000 1000 1800000 0 7.7.7.7)
check "G queued at position 4"     "4"        "$(( $(f "$out" 3) + 1 ))"
out=$(ev "$P" "$((NOW + 2000))" poll G 3 0 10 1000 60000 300000 1000 1800000 0 7.7.7.7)
check "3 expired leases reclaimed" "3"        "$(f "$out" 2)"
check "G moved up to position 1"   "1"        "$(( $(f "$out" 3) + 1 ))"
check "G still queued"             "queued"   "$(f "$out" 1)"
out=$($R zcard "$P:sessions")
check "3 slots filled by promotion" "3"       "$out"
echo

# ------------------------------------------------------------- heartbeat
P="t{hb}"
flush_p "$P"
echo "[heartbeat keeps the queue slot]"
out=$(ev "$P" "$NOW" admit H1 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 500)
check "H1 queued"                 "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$NOW" hb H1 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 500)
check "heartbeat keeps it queued" "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$((NOW + 20000))" hb H1 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 500)
check "heartbeat at +20s"         "queued"   "$(f "$out" 1)"
hb=$($R zscore "$P:queue_hb" H1)
check "heartbeat timestamp moved" "$((NOW + 20000))" "$hb"
out=$(ev "$P" "$((NOW + 25000))" hb H1 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 500)
check "still queued after 2nd hb" "queued"   "$(f "$out" 1)"
out=$(ev "$P" "$((NOW + 56000))" poll H1 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 500)
check "dropped after hb timeout"  "expired"  "$(f "$out" 1)"
check "removed from queue"        "0"        "$($R zcard "$P:queue")"
check "removed from heartbeat zset" "0"      "$($R zcard "$P:queue_hb")"
echo

# ------------------------------------------------- release drops queue entry
P="t{rel}"
flush_p "$P"
echo "[release removes a queued visitor]"
out=$(ev "$P" "$NOW" admit L1 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 500)
check "L1 queued"                 "queued"   "$(f "$out" 1)"
check "queue has 1"               "1"        "$($R zcard "$P:queue")"
out=$(ev "$P" "$NOW" release L1 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 500)
check "release ok"                "released" "$(f "$out" 1)"
check "queue empty"               "0"        "$($R zcard "$P:queue")"
check "heartbeat zset empty"      "0"        "$($R zcard "$P:queue_hb")"
echo

# ------------------------------------------------------- batched cleanup
P="t{batch}"
flush_p "$P"
echo "[cleanup is batched]"
for i in $(seq 1 1000); do
  $R zadd "$P:queue_ts" $((NOW - 3600000)) "s$i" >/dev/null
  $R zadd "$P:queue" $i "s$i" >/dev/null
  $R zadd "$P:queue_hb" $((NOW - 3600000)) "s$i" >/dev/null
done
before=$($R zcard "$P:queue")
out=$(ev "$P" "$NOW" poll X 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 100 500)
after=$($R zcard "$P:queue")
check "queue had 1000"            "1000"     "$before"
check "single pass removed <=200" "yes"      "$([ "$((before - after))" -le 200 ] && echo yes || echo no)"
check "not all removed at once"   "yes"      "$([ "$after" -gt 0 ] && echo yes || echo no)"
check "queue_ts keeps the rest"  "800"      "$($R zcard "$P:queue_ts")"
check "heartbeat zset keeps rest"  "800"      "$($R zcard "$P:queue_hb")"
ev "$P" "$NOW" poll X 0 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 100 500 >/dev/null
check "one more pass removed 200"  "600"      "$($R zcard "$P:queue")"
echo

# ------------------------------------------------------- promote batch cap
P="t{pb}"
flush_p "$P"
echo "[promotion is capped per call]"
for i in $(seq 1 50); do
  $R zadd "$P:queue" $i "s$i" >/dev/null
  $R zadd "$P:queue_ts" $NOW "s$i" >/dev/null
  $R zadd "$P:queue_hb" $NOW "s$i" >/dev/null
done
out=$(ev "$P" "$NOW" release X 1000 0 10 300000 60000 300000 1000 1800000 0 1.2.3.4 30000 1000 10)
check "promoted at most 10"       "10"       "$(f "$out" 3)"
check "40 still queued"           "40"       "$($R zcard "$P:queue")"
echo

echo "-------------------------------------------"
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
