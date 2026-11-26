#!/usr/bin/env bash
# Load test: hammer the protected path and verify the invariants that matter.
#   - admitted requests never exceed max_active
#   - everyone else is queued (302), nobody falls through
#   - latency stays sane
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTTP_PORT="${WR_HTTP_PORT:-8080}"
REDIS_PORT="${WR_REDIS_PORT:-6399}"
BASE="http://127.0.0.1:$HTTP_PORT"
R="redis-cli -p $REDIS_PORT"
# bash 3.2 appends a stray "}" to ${VAR:-default} when VAR is set,
# so the default is spelled out separately
if [ -z "${WR_KEY_PREFIX:-}" ]; then
  PREFIX='wr:{wr}'
else
  PREFIX="$WR_KEY_PREFIX"
fi
CONC="${WR_LOAD_CONC:-50}"
TOTAL="${WR_LOAD_TOTAL:-500}"
MAX_ACTIVE="${WR_LOAD_MAX_ACTIVE:-20}"
TMP="${WR_LOAD_TMP:-$PROJECT_DIR/.run/loadtmp}"
mkdir -p "$TMP"

"$PROJECT_DIR/scripts/dev_down.sh" >/dev/null 2>&1
env WR_MAX_ACTIVE="$MAX_ACTIVE" WR_ADMIT_RATE=0 WR_BURST=200 WR_EXEC=1 \
  "$PROJECT_DIR/scripts/dev_up.sh" >> "$PROJECT_DIR/.run/logs/stdout.log" 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if curl -sS -m 1 -o /dev/null "$BASE/" 2>/dev/null; then break; fi
  sleep 0.2
done

$R --scan --pattern "$PREFIX:*" | xargs -r $R del >/dev/null 2>&1

echo "load test: total=$TOTAL conc=$CONC max_active=$MAX_ACTIVE"

seq 1 "$TOTAL" | xargs -P "$CONC" -I{} curl -s -o /dev/null -w '%{http_code} %{time_total}\n' "$BASE/app/" > "$TMP/out"

python3 "$PROJECT_DIR/scripts/_load_report.py" "$TMP/out" "$MAX_ACTIVE"
rc=$?

ACTIVE=$($R zcard "$PREFIX:sessions")
QUEUED=$($R zcard "$PREFIX:queue")
echo "  redis      : active=$ACTIVE queued=$QUEUED"
if [ "$ACTIVE" -gt "$MAX_ACTIVE" ]; then
  echo "  FAIL: active $ACTIVE > max_active $MAX_ACTIVE"
  rc=1
fi

"$PROJECT_DIR/scripts/dev_down.sh" >/dev/null 2>&1
exit $rc
