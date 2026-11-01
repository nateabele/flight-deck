#!/usr/bin/env bash
# Task 11 acceptance, Node half: the crash and authority matrix, retention and read-only behaviour, and the replay corpus at test
# size (full replay versus snapshot plus tail). Nothing here opens a window or touches the app.
#
#   ./scripts/test-canvas-acceptance.sh            typecheck + acceptance tests
#   ./scripts/test-canvas-acceptance.sh --corpus   also the full 1,000 nodes / 10,000 events / 100 checkpoints recovery measurement
#                                                  (about 30 minutes and 8 GB of memory: it is a measurement, not a gate), JSON on stdout
#
# The native-limit, recovery-lifecycle, legacy-import and archive tests drive the production engine through the real bridge into the real native
# storage: ./scripts/build-canvas-native-host.sh builds that headless host (no window, no app) and this script runs it first.
#
# Serialize with Xcode, npm ci and m3 jobs: the native Canvas asset phase replaces node_modules.
set -euo pipefail
"$(dirname "$0")/build-canvas-native-host.sh"
cd "$(dirname "$0")/../Resources/Canvas"
npm run -s typecheck
npm run -s test:acceptance
if [ "${1:-}" = "--corpus" ]; then npm run -s corpus; fi
echo 'CANVAS ACCEPTANCE PASS'
