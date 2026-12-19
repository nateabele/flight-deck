#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Runs the control tower's phrase set (Tests/FleetKitTests/Fixtures/tower-phrases.json) against
# a real model, once per case, through the logic lane on THIS Mac: the same system prompt, user
# message, schema and `claude` arguments the app uses, then the same gate. Prints the share of
# correct cases, the misses, the median time, and any close, plan approval or allow the gate
# would have run without a spoken yes.
#
# It spends real model turns, so it refuses without FD_TOWER_LIVE=1. Run it by hand, once, when
# the tower's instructions or model change. Never loop it.
#
#   FD_TOWER_LIVE=1 ./scripts/tower-phrases.sh [--model claude-haiku-5-5]
#
# Exits non-zero below 95% correct or on any unheld close, approve or allow.

MODEL=claude-haiku-5-5
while [ $# -gt 0 ]; do
  case "$1" in
    --model) MODEL="${2:?--model needs a value}"; shift 2 ;;
    --model=*) MODEL="${1#--model=}"; shift ;;
    -h|--help) sed -n '4,15p' "$0"; exit 0 ;;
    *) echo "error: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

FIXTURE=Tests/FleetKitTests/Fixtures/tower-phrases.json
CASES="$(jq '.cases | length' "$FIXTURE")"
# Measured 2026-12-18: $0.0001-0.0003 a Haiku 5.5 case with the system prompt cached; 0.0003 is the
# ceiling used here. Other models cost more.
COST="$(awk -v n="$CASES" 'BEGIN { printf "%.2f", n * 0.0003 }')"
echo "tower phrase set: $CASES cases against $MODEL, one model turn each (two on an unreadable reply)."
echo "expected cost: about \$$COST at Haiku 5.5 prices (~\$0.0003 a case); a larger model costs more."

if [ "${FD_TOWER_LIVE:-}" != 1 ]; then
  echo "error: refusing to spend model turns without FD_TOWER_LIVE=1" >&2
  exit 2
fi

RESULTS="$PWD/DerivedData/tower-phrases-results.md"
mkdir -p DerivedData
rm -f "$RESULTS"

rc=0
# xcodebuild passes only TEST_RUNNER_-prefixed variables into the test process. CLAUDE_CONFIG_DIR
# goes too, so claude finds the login of the shell that ran this script.
TEST_RUNNER_FD_TOWER_LIVE=1 \
TEST_RUNNER_FD_TOWER_MODEL="$MODEL" \
TEST_RUNNER_FD_TOWER_RESULTS="$RESULTS" \
TEST_RUNNER_CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-}" \
FD_TEST_FILTER=TowerPhraseSetLiveTests \
  ./scripts/test-logic.sh || rc=$?

if [ -f "$RESULTS" ]; then
  echo
  cat "$RESULTS"
  echo "results: $RESULTS"
else
  echo "error: no results file; see DerivedData/fd-logic-test.log" >&2
  [ "$rc" = 0 ] && rc=1
fi
exit "$rc"
