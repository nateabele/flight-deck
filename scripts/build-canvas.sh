#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../Resources/Canvas"
# Build-time Node only; the resulting bundle runs directly in WebKit.
npm ci --ignore-scripts --no-audit --no-fund
npm run build
npm test
