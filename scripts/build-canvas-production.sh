#!/usr/bin/env bash
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
cd "$(dirname "$0")/../Resources/Canvas"
command -v node >/dev/null || { echo 'Canvas build needs Node >=22.17 (build tooling only).' >&2; exit 1; }
npm ci --ignore-scripts --no-audit --no-fund
npm run build:production
