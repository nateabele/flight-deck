#!/usr/bin/env bash
# Tests/fd-abduco/run_all.sh — aggregate runner: build, unit trim of the
# output-log helper, its query-scanning and mode-tracking coverage, baseline
# create/list/exit roundtrip, replay, the ATTACH/RESIZE race regression,
# client input during an undrained replay, the attach client draining an
# old daemon's replay while it has input to send, recovery from a client too
# far behind while the child cannot read its input, budget-trim, the mode-preamble
# wire-protocol regression, the alternate-screen attach behavior, and the
# pidfile sidecar, and a child's exit reaching the real attach client, in one
# shot.
#
# `cd "$(dirname "$0")"` first so this works regardless of the caller's cwd
# (repo root, this directory, or anywhere else) and regardless of whether it
# is invoked as `bash Tests/fd-abduco/run_all.sh`, `./run_all.sh`, or via a
# relative/absolute path to the script itself.
set -euo pipefail
cd "$(dirname "$0")"
bash run_outlog_test.sh
bash run_outlog_queries_test.sh
bash run_outlog_modes_test.sh
bash baseline_smoke.sh
bash run_replay_test.sh
bash run_replay_busy_test.sh
bash run_input_during_replay_test.sh
bash run_client_keeps_reading_test.sh
bash run_backlog_recovery_test.sh
bash run_trim_test.sh
bash run_mode_preamble_test.sh
bash run_alt_screen_test.sh
bash run_pidfile_test.sh
bash run_exit_test.sh
bash run_reused_path_test.sh
echo "ALL fd-abduco tests OK"
