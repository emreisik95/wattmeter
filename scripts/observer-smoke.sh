#!/bin/bash
# Rebuild the local bundle and sample only the instance started by this test.
# Run after structural changes, before re-signing.
set -euo pipefail
cd "$(dirname "$0")/.."

RED='\033[0;31m'; GRN='\033[0;32m'; NC='\033[0m'
fail() { echo -e "${RED}FAIL: $*${NC}" >&2; exit 1; }
ok()   { echo -e "${GRN}OK${NC}   $*"; }

echo "== build + verify =="
./build.sh
./scripts/observer.sh || fail "static checks failed"

echo "== launch =="
"$PWD/Wattmeter.app/Contents/MacOS/Wattmeter" -SUEnableAutomaticChecks NO -app.monitorPricing NO -app.monitorStatus NO &
PID=$!
trap 'kill -TERM "$PID" 2>/dev/null || true' EXIT
sleep 8
kill -0 "$PID" 2>/dev/null || fail "app crashed within 8s"
RSS=$(ps -o rss= -p "$PID" | tr -d ' ')
RSS_MB=$(( RSS / 1024 ))
echo "RSS = ${RSS_MB} MB"
(( RSS_MB > 400 )) && fail "RSS ${RSS_MB} MB exceeds 400 MB ceiling"
ok "smoke pass (PID $PID, RSS ${RSS_MB}MB)"
echo
echo -e "${GRN}== SMOKE OK — remember to re-sign before redistributing ==${NC}"
