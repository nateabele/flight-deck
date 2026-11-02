#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p spike/.build/CanvasSpike.app/Contents/MacOS
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
xcrun swiftc -swift-version 5 spike/Probe.swift -g -o spike/.build/CanvasSpike.app/Contents/MacOS/canvas-probe -framework AppKit -framework WebKit -framework Network -lsqlite3
cat > spike/.build/CanvasSpike.app/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.flightdeck.CanvasSpike</string><key>CFBundleExecutable</key><string>canvas-probe</string><key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/></dict></plist>
PLIST
python3 spike/drive-probe.py spike/.build/CanvasSpike.app/Contents/MacOS/canvas-probe "$PWD/dist" "$PWD/spike/evidence"
