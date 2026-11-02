#!/usr/bin/env bash
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd "$(dirname "$0")/.."
fixture_tmp=$(mktemp -d /tmp/flightdeck-canvas-kit.XXXXXX)
trap 'rm -rf "$fixture_tmp"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library -framework AppKit -framework WebKit \
  Tests/CanvasKit/NativeReferenceGallery.swift -o "$fixture_tmp/reference"
if [ "${1:-}" != "--build-only" ]; then
  if [ "$#" -eq 0 ]; then set -- --headless; fi
  "$fixture_tmp/reference" "$@"
fi
