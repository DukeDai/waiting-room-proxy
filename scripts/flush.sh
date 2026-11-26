#!/usr/bin/env bash
# Remove all waiting-room state from redis (dev convenience).
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="${WR_RUN_DIR:-$PROJECT_DIR/.run}"
REDIS_PORT="${WR_REDIS_PORT:-6399}"
redis-cli -p "$REDIS_PORT" --scan --pattern 'wr:*' | xargs -r redis-cli -p "$REDIS_PORT" del >/dev/null
echo "[flush] cleared wr:* keys on port $REDIS_PORT"
