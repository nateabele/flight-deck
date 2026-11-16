#!/usr/bin/env bash
# Tests/fd-abduco/run_exit_test.sh — the real attach client, on a real pty
# (`script`), sees the child's exit: it gets the replay, then MSG_EXIT with the
# child's status, and exits. The daemon queues what it sends to a client (see
# server_send_packet() in server.c), and MSG_EXIT is queued once per client, so
# this pins that a client still hears the exit, after everything before it.
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/build-fd-abduco.sh
BIN=vendor/fd-abduco-artifacts/fd-abduco
SOCK=$(mktemp -u /tmp/fdx.XXXXXX).sock
OUT=$(mktemp /tmp/fdx-out.XXXXXX)
cleanup() {
	pkill -f "$SOCK" 2>/dev/null || true
	rm -f "$OUT"
}
trap cleanup EXIT

# 300 KB of history first, so the replay is still being sent when it exits.
"$BIN" -n "$SOCK" sh -c 'head -c 300000 /dev/zero | tr "\000" X; printf "\nBEFORE-EXIT\n"; sleep 1; exit 7'
sleep 0.3
test -S "$SOCK"

# `script` gives the client the tty it insists on. Bounded, so a client that
# never hears the exit fails the test instead of hanging it.
script -q "$OUT" "$BIN" -a "$SOCK" < /dev/null > /dev/null 2>&1 &
pid=$!
for _ in $(seq 1 100); do
	kill -0 "$pid" 2>/dev/null || break
	sleep 0.1
done
if kill -0 "$pid" 2>/dev/null; then
	kill "$pid" 2>/dev/null || true
	echo "FAIL: the attached client never exited after the session's child did" >&2
	exit 1
fi

grep -q "BEFORE-EXIT" "$OUT" || { echo "FAIL: replay/live output missing before the exit" >&2; exit 1; }
grep -q "session terminated with exit status 7" "$OUT" || {
	echo "FAIL: client did not report the child's exit status" >&2
	tail -c 400 "$OUT" >&2
	exit 1
}
test "$(tr -cd X < "$OUT" | wc -c | tr -d ' ')" -ge 300000 || { echo "FAIL: replay cut short" >&2; exit 1; }
echo "exit OK"
