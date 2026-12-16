#!/usr/bin/env bash
# The first run of a person who does not write code, with a REAL claude, in the real app on the UI-test
# Mac: "Do you write code?", No, and on to a product (GuidedLiveUITests).
#
# NEVER run it unasked, never loop it: it spends real model turns and holds the UI-test Mac for up to
# half an hour. Refuses without FD_GUIDED_LIVE=1.
#
# That Mac has somebody's own claude, preferences and projects. Nothing of them is used but claude's
# API key, which comes from the login shell:
#   - the app's state and claude's profile are new folders, so claude asks here what it asks a person
#     on their first day. Its settings leave out ~/.claude/CLAUDE.md, which claude otherwise finds from
#     every folder below the home folder, whatever its profile is.
#   - the preferences are a defaults domain of their own (-FlightDeckPreferencesSuite): answering "No"
#     in the shared one would switch the installed app to guided mode.
#   - the product goes to ~/Products, where the app makes it. If that is already there, this refuses,
#     since it deletes it afterwards.
#
# Made and removed from here, because the UI-test runner is sandboxed: it can read that Mac and write
# nothing on it. What it saw comes back to DerivedData/guided-live: screenshots, the terminal at each
# step, timeline.txt, claude's transcripts and what it made.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "${FD_GUIDED_LIVE:-}" != 1 ]; then
  echo "GUIDED LIVE REFUSED: this spends real model turns. Set FD_GUIDED_LIVE=1 if that is meant."
  exit 2
fi
source scripts/lib-local-env.sh
fd_load_local_env
if [ -z "${FD_UITEST_HOST:-}" ]; then
  echo "GUIDED LIVE FAIL: no UI-test host configured."
  echo "            cp scripts/local.env.example scripts/local.env and set FD_UITEST_HOST"
  exit 2
fi
HOST=$FD_UITEST_HOST
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5)
[ -n "${FD_UITEST_SSH_KEY:-}" ] && SSH_OPTS+=(-o IdentitiesOnly=yes -i "$FD_UITEST_SSH_KEY")
# The remote login shell is fish: every remote command is bash fed on stdin.
remote() { ssh "${SSH_OPTS[@]}" "$HOST" bash -s -- "$@"; }

RUN="$(date +%s | tail -c 5)$$"
# Short: the app's control socket is in here, and a socket's path holds 103 bytes.
ROOT="/tmp/fdgl-$RUN"
SUITE="dev.flightdeck.guided-live-$RUN"
OUT="DerivedData/guided-live"
rm -rf "$OUT"; mkdir -p "$OUT/raw"

MADE=0
clean_up() {
  local rc=$?
  set +e
  [ "$MADE" -eq 1 ] || exit "$rc"
  # Claude's own record of the conversation, and what it made, without what npm brought.
  rsync -a -e "ssh ${SSH_OPTS[*]}" "$HOST:$ROOT/claude/projects/" "$OUT/transcripts/" >/dev/null 2>&1
  rsync -a -e "ssh ${SSH_OPTS[*]}" --exclude node_modules --exclude .git "$HOST:Products/" "$OUT/products/" >/dev/null 2>&1
  remote "$ROOT" "$SUITE" <<'REMOTE'
root=$1 suite=$2
case $root in /tmp/fdgl-?*) ;; *) echo "not cleaning up: no folder named" >&2; exit 0 ;; esac
# smoke-remote.sh has ended the tabs. A server claude detached is found by the folder it runs in.
servers() { lsof -a -u "$(id -u)" -d cwd -Fpn 2>/dev/null | awk -v p="n$HOME/Products" '/^p/ { pid = substr($0, 2) } $0 == p || index($0, p "/") == 1 { print pid }'; }
for pid in $(servers); do kill -TERM "$pid" 2>/dev/null; done
sleep 1
for pid in $(servers); do kill -KILL "$pid" 2>/dev/null; done
rm -rf "$root" "$HOME/Products/First product"
rmdir "$HOME/Products" 2>/dev/null
defaults delete "$suite" >/dev/null 2>&1
[ -e "$HOME/Products" ] && echo "[guided-live] left in ~/Products: $(ls -A "$HOME/Products")"
exit 0
REMOTE
  exit "$rc"
}
trap clean_up EXIT

if ! REMOTE_HOME=$(remote "$ROOT" "$SUITE" <<'REMOTE'
set -e
root=$1 suite=$2
[ ! -e "$HOME/Products" ] || { echo "~/Products is already there" >&2; exit 1; }
umask 077
mkdir "$root" "$root/claude"
printf '{"claudeMdExcludes": ["%s/.claude/**"]}\n' "$HOME" > "$root/claude/settings.json"
id=F11D0000-0000-4000-8000-000000000002
account=$(printf '{"agent":"claude","displayName":"First run","home":"file://%s/claude/","id":"%s"}' "$root" "$id")
json=$(printf '{"globalFlags":{"passthrough":[],"values":{}},"projectFlags":{},"shell":{"clearChildSessionMarker":true,"environment":{}},"storedAccountList":{"entries":[{"account":%s}]},"storedAccounts":[%s],"storedAgentAccountDefaults":{"accounts":{"claude":"%s"}}}' "$account" "$account" "$id")
defaults write "$suite" preferences.v1 -data "$(printf %s "$json" | xxd -p | tr -d '\n')"
echo "$HOME"
REMOTE
); then
  echo "GUIDED LIVE FAIL: could not prepare $HOST (see above)"
  exit 2
fi
MADE=1

set +e
FD_UITEST_ONLY="FlightDeckUITests/GuidedLiveUITests" \
  TEST_RUNNER_GUIDED_LIVE_ROOT="$ROOT" \
  TEST_RUNNER_GUIDED_LIVE_SUITE="$SUITE" \
  TEST_RUNNER_GUIDED_LIVE_HOME="$REMOTE_HOME" \
  ./scripts/smoke-remote.sh
rc=$?
set -e

grep -E 'GUIDED-LIVE|error:' DerivedData/smoke-remote/run.log > "$OUT/timeline.txt" 2>/dev/null || true
if xcrun xcresulttool export attachments --path DerivedData/smoke-remote/run.xcresult --output-path "$OUT/raw" >/dev/null 2>&1; then
  # By the names the test gave them, which sort in the order they were taken.
  python3 - "$OUT" <<'PY'
import json, os, re, sys
out = sys.argv[1]
for test in json.load(open(out + "/raw/manifest.json")):
    for a in test["attachments"]:
        stem, ext = os.path.splitext(a.get("suggestedHumanReadableName") or a["exportedFileName"])
        stem = re.sub(r"_\d+_[0-9A-Fa-f-]{36}$", "", stem).replace("/", "_")
        os.replace(os.path.join(out, "raw", a["exportedFileName"]), os.path.join(out, stem + ext))
PY
fi
echo "[guided-live] screenshots, terminal and timeline -> $OUT"
if [ "$rc" -ne 0 ]; then
  echo "GUIDED LIVE FAIL (rc=$rc), see $OUT/timeline.txt"
  exit "$rc"
fi
echo "GUIDED LIVE PASS"
