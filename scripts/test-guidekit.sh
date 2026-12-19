#!/usr/bin/env bash
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd "$(dirname "$0")/.."

# Packages/GuideKit's pure rules (the guided project's brief state), on THIS Mac: no app, no
# window, no remote lock. `set -e` plus `swift test`'s own status means a build error or a failing
# test exits non-zero, which scripts/test-logic.sh relies on.
swift test --package-path Packages/GuideKit
