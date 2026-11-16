#!/usr/bin/env bash
# Tests/fd-abduco/run_backlog_recovery_test.sh — the daemon must never wedge
# itself writing input to a pty whose child cannot read it.
#
# Past a client's backlog limit the daemon stops reading the pty, so a child
# like claude, whose tty writes block, stops reading its input. A daemon that
# then writes client input to the pty with a blocking write sits in the kernel
# for good: nothing reads the pty again, so the child never drains its input,
# and killing the client that caused it changes nothing. This test builds that
# state (a client that never reads, a child that writes 512-byte blocks and
# reads stdin only between them, 64 KiB typed by a second client), kills the
# stuck client, and requires every typed byte to reach the child and a new
# attach to get its replay. (Found in review of the send-queue change,
# 2026-11-14; the daemon before it never read input while stuck, so it
# recovered.)
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/build-fd-abduco.sh
BIN=vendor/fd-abduco-artifacts/fd-abduco
SOCK=$(mktemp -u /tmp/fdbr.XXXXXX).sock
MARK=$(mktemp /tmp/fdbr-mark.XXXXXX)
TYPED=$(mktemp /tmp/fdbr-typed.XXXXXX)
INPUT=65536
STUCK=
TYPIST=
cleanup() {
	[ -n "$STUCK" ] && kill "$STUCK" 2>/dev/null || true
	if [ -n "$TYPIST" ]; then
		kill "$TYPIST" 2>/dev/null || true
		wait "$TYPIST" 2>/dev/null || true
	fi
	pkill -f "$SOCK" 2>/dev/null || true
	rm -f "$MARK" "$TYPED"
}
trap cleanup EXIT

cc -Wall -O0 -o /tmp/fd_tty_writer Tests/fd-abduco/test_tty_writer.c
cc -Wall -O0 -I vendor/fd-abduco -o /tmp/fd_backlog_clients Tests/fd-abduco/test_backlog_clients.c

# A 1 MiB ring puts the backlog limit at about 17 MiB, which the child fills
# in well under the 4 s the stuck client is given.
MARK="$MARK" FD_OUTLOG_BUDGET=1048576 "$BIN" -n "$SOCK" /tmp/fd_tty_writer
sleep 0.5
test -S "$SOCK"

/tmp/fd_backlog_clients stuck "$SOCK" &
STUCK=$!
sleep 4

/tmp/fd_backlog_clients typist "$SOCK" "$INPUT" > "$TYPED" &
TYPIST=$!
for _ in $(seq 1 120); do
	[ -s "$TYPED" ] && break
	sleep 0.1
done

kill "$STUCK"
wait "$STUCK" 2>/dev/null || true
STUCK=

got=0
for _ in $(seq 1 100); do
	got=$(wc -c < "$MARK" | tr -d ' ')
	[ "$got" -ge "$INPUT" ] && break
	sleep 0.1
done
probe=$(/tmp/fd_backlog_clients probe "$SOCK")

echo "typed $(cat "$TYPED" 2>/dev/null || echo '?') of $INPUT; child received $got; new attach received $probe bytes"
if [ "$got" -ne "$INPUT" ] || [ "$probe" -le 0 ]; then
	echo "FAIL: the daemon wedged writing input to a pty its child could not read" >&2
	exit 1
fi
echo "backlog recovery OK"
