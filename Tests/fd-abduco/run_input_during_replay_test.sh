#!/usr/bin/env bash
# Tests/fd-abduco/run_input_during_replay_test.sh — a client's input must reach
# the session while that client's attach replay is still undrained (see
# test_input_during_replay.c). Each session's child prints a 2,000,000-byte
# ring, says it is ready, then waits for input and writes it to a file:
#   line  one typed line, the phone-prompt case
#   bulk  64 KiB of raw input, more than both socket buffers hold: the deadlock
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/build-fd-abduco.sh
BIN=vendor/fd-abduco-artifacts/fd-abduco
BYTES=2000000
BULK=65536
SOCKS=()
DIRS=()

cleanup() {
	for sock in ${SOCKS[@]+"${SOCKS[@]}"}; do pkill -f "$sock" 2>/dev/null || true; done
	for dir in ${DIRS[@]+"${DIRS[@]}"}; do rm -rf "$dir"; done
}
trap cleanup EXIT

cc -Wall -O0 -I vendor/fd-abduco -o /tmp/fd_input_during_replay_test Tests/fd-abduco/test_input_during_replay.c

run_case() {
	local mode=$1 sock dir
	sock=$(mktemp -u /tmp/fdir.XXXXXX).sock
	dir=$(mktemp -d /tmp/fdir-files.XXXXXX)
	SOCKS+=("$sock")
	DIRS+=("$dir")
	local ready="$dir/ready" mark="$dir/input"

	# The ring holds all of the output (budget 4 MiB > 2 MB), so the replay is
	# exactly BYTES of 'X'. The child reads its input only after printing it.
	local script
	if [ "$mode" = line ]; then
		script='head -c "$BYTES" /dev/zero | tr "\000" X
			: > "$READY"
			read line
			printf "%s\n" "$line" > "$MARK.tmp" && mv "$MARK.tmp" "$MARK"
			sleep 30'
	else
		script='head -c "$BYTES" /dev/zero | tr "\000" X
			stty raw -echo
			: > "$READY"
			head -c "$BULK" > "$MARK.tmp" && mv "$MARK.tmp" "$MARK"
			sleep 30'
	fi
	FD_OUTLOG_BUDGET=4194304 READY="$ready" MARK="$mark" BYTES="$BYTES" BULK="$BULK" \
		"$BIN" -n "$sock" sh -c "$script"

	for _ in $(seq 1 100); do
		[ -e "$ready" ] && break
		sleep 0.05
	done
	test -e "$ready"
	# The daemon reads the last of the output after the child has written it.
	sleep 0.3

	if [ "$mode" = line ]; then
		/tmp/fd_input_during_replay_test "$sock" "$mark" "$BYTES"
		grep -qx "PING-42" "$mark"
	else
		/tmp/fd_input_during_replay_test "$sock" "$mark" "$BYTES" "$BULK"
		test "$(wc -c < "$mark" | tr -d ' ')" = "$BULK"
	fi
}

run_case line
run_case bulk
echo "input during replay OK"
