#!/usr/bin/env bash
# Run the whole verification suite and keep the logs.
#
#   ./scripts/verify_all.sh
#
# Produces:
#   verification/engine-test.log      redis-side engine unit tests
#   verification/functional-test.log   end-to-end tests against the edge
#   verification/load-test.log         concurrency test + invariants
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$PROJECT_DIR/verification"
mkdir -p "$OUT_DIR"

FAILED=0

banner() { printf '\n=== %s ===\n' "$1"; }

banner "engine unit tests (redis only)"
if "$PROJECT_DIR/scripts/test_engine.sh" 2>&1 | tee "$OUT_DIR/engine-test.log"; then
  echo "engine: OK"
else
  echo "engine: FAILED"
  FAILED=1
fi

banner "end-to-end functional tests"
if "$PROJECT_DIR/scripts/test_functional.sh" 2>&1 | tee "$OUT_DIR/functional-test.log"; then
  echo "functional: OK"
else
  echo "functional: FAILED"
  FAILED=1
fi

banner "load test"
if "$PROJECT_DIR/scripts/test_load.sh" 2>&1 | tee "$OUT_DIR/load-test.log"; then
  echo "load: OK"
else
  echo "load: FAILED"
  FAILED=1
fi

banner "keepalive circuit breaker"
if node "$PROJECT_DIR/scripts/_test_keepalive.js" 2>&1 | tee "$OUT_DIR/keepalive-test.log"; then
  echo "keepalive: OK"
else
  echo "keepalive: FAILED"
  FAILED=1
fi

banner "token propagation (proxy mode)"
if "$PROJECT_DIR/scripts/test_token_pass.sh" 2>&1 | tee "$OUT_DIR/token-test.log"; then
  echo "token: OK"
else
  echo "token: FAILED"
  FAILED=1
fi

banner "summary"
if [ "$FAILED" -eq 0 ]; then
  echo "ALL SUITES PASSED"
else
  echo "SOME SUITES FAILED"
fi
exit $FAILED
