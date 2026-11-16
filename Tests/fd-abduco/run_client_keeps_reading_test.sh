#!/usr/bin/env bash
# Tests/fd-abduco/run_client_keeps_reading_test.sh — the real attach client,
# given input while an old-style daemon writes replay at it without reading,
# must keep draining the replay and deliver all of its input once the daemon
# reads again (see test_client_keeps_reading.c). `script` gives the client the
# tty it insists on; the input is fed through it after the client is in raw
# mode, and its stdin is held open so `script` does not end the session early.
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/build-fd-abduco.sh
BIN=vendor/fd-abduco-artifacts/fd-abduco
SOCK=$(mktemp -u /tmp/fdck.XXXXXX).sock
LOG=$(mktemp /tmp/fdck-log.XXXXXX)
INPUT=65536
FEEDER=
CLIENT=
cleanup() {
	[ -n "$CLIENT" ] && kill "$CLIENT" 2>/dev/null || true
	[ -n "$FEEDER" ] && kill "$FEEDER" 2>/dev/null || true
	rm -f "$SOCK" "$LOG"
}
trap cleanup EXIT

cc -Wall -O0 -I vendor/fd-abduco -o /tmp/fd_client_keeps_reading_test Tests/fd-abduco/test_client_keeps_reading.c

/tmp/fd_client_keeps_reading_test "$SOCK" "$INPUT" 3 > "$LOG" 2>&1 &
server=$!
for _ in $(seq 1 100); do
	grep -q listening "$LOG" 2>/dev/null && break
	sleep 0.05
done

{ sleep 0.5; head -c "$INPUT" /dev/zero | tr '\000' i; sleep 15; } |
	script -q /dev/null "$BIN" -a "$SOCK" > /dev/null 2>&1 &
CLIENT=$!

set +e
wait "$server"
rc=$?
set -e
cat "$LOG"
exit $rc
