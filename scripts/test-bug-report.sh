#!/usr/bin/env bash
# scripts/test-bug-report.sh — the bug-report Worker's gate: types, the bundle `wrangler deploy` would
# upload, its tests on that bundle, then the live test's own steps against `wrangler dev`.
#
# Everything runs on local storage and nothing reaches the Cloudflare account: the deploy is a
# --dry-run and the email binding is simulated. The test of the deployed Worker is a separate command,
# `npm run live-test` in services/bug-report, because that one stores and emails a real report.
set -euo pipefail
cd "$(dirname "$0")/../services/bug-report"
export WRANGLER_HIDE_BANNER=true WRANGLER_SEND_METRICS=false
# Checked, not run: an install may have to go through whatever guards packages on this machine.
npm ls --depth=0 >/dev/null 2>&1 || { echo "dependencies are missing or out of date; run: npm ci --prefix $PWD"; exit 2; }
npm test
npm run live-test -- --local
echo "BUG REPORT PASS"
