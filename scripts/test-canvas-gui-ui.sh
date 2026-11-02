#!/usr/bin/env bash
# The Canvas GUI gate that needs PHYSICAL input, on the dedicated UI-test Mac only.
#
# A process started over ssh there may not post mouse or keyboard events (CGPreflightPostEventAccess is false), but the XCUITest runner may.
# So the gate is a UI test (UITests/FlightDeckUITests/CanvasGuiUITests.swift) that launches a small app, built here from the production
# Canvas host files by scripts/test-canvas-webkit.sh's sources, and drives its real NSAlert with real clicks and a real Return key. The app
# never starts Flight Deck, and the Flight Deck app is not what is under test (it has Canvas off under UI-test isolation).
#
# Never run on this Mac. Holds the remote lock through smoke-remote.sh.
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd "$(dirname "$0")/.."
source scripts/lib-local-env.sh
fd_load_local_env
HOST=${FD_UITEST_HOST:?no UI-test host configured}
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5)
[ -n "${FD_UITEST_SSH_KEY:-}" ] && SSH_OPTS+=(-o IdentitiesOnly=yes -i "$FD_UITEST_SSH_KEY")
APP=build/canvas-gui-app/CanvasGui.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
CANVAS_WEBKIT_OUT=build/canvas-gui-app CANVAS_WEBKIT_FLAGS="-O -target arm64-apple-macos14.0" ./scripts/test-canvas-webkit.sh --build-only
mv build/canvas-gui-app/harness "$APP/Contents/MacOS/CanvasGui"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CanvasGui</string>
<key>CFBundleIdentifier</key><string>dev.flightdeck.canvasgui</string>
<key>CFBundleName</key><string>CanvasGui</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
REMOTE_HOME=$(ssh "${SSH_OPTS[@]}" "$HOST" 'echo $HOME')
REMOTE_APP="$REMOTE_HOME/flightdeck-uitests/CanvasGui.app"
rsync -a --delete -e "ssh ${SSH_OPTS[*]}" "$APP/" "$HOST:flightdeck-uitests/CanvasGui.app/"
# The canvas window and adapter flow reads the production bundle and the adapter fixture from a root folder.
ROOT=build/canvas-gui-root
rm -rf "$ROOT"; mkdir -p "$ROOT/Resources/Canvas/test/fixtures"
cp -R Resources/Canvas/production "$ROOT/Resources/Canvas/"; cp -R Resources/Canvas/test/fixtures/adapter-project "$ROOT/Resources/Canvas/test/fixtures/"
rsync -a --delete -e "ssh ${SSH_OPTS[*]}" "$ROOT/" "$HOST:flightdeck-uitests/canvas-gui-root/"
FLIGHTDECK_TEST_THROTTLE=${FLIGHTDECK_TEST_THROTTLE:-0} FD_UITEST_ONLY="FlightDeckUITests/CanvasGuiUITests" TEST_RUNNER_CANVAS_GUI_APP="$REMOTE_APP" TEST_RUNNER_CANVAS_GUI_ROOT="$REMOTE_HOME/flightdeck-uitests/canvas-gui-root" ./scripts/smoke-remote.sh
