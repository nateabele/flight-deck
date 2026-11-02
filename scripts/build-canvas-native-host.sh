#!/usr/bin/env bash
set -euo pipefail
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
cd "$(dirname "$0")/.."
# Headless native Canvas host for the Node acceptance tests: the real CanvasStorage (SQLite, blobs, leases) behind the
# real CanvasBridge request handler, driven over stdin/stdout. Opens no window and never launches the app.
out=${CANVAS_NATIVE_HOST_OUT:-build/canvas-native-host}
mkdir -p "$out"
xcrun swiftc -swift-version 5 -parse-as-library -framework AppKit -framework WebKit -lsqlite3 \
  Sources/FlightDeck/Canvas/CanvasJSON.swift Sources/FlightDeck/Canvas/CanvasStorageEnvelope.swift \
  Sources/FlightDeck/Canvas/CanvasStorage.swift Sources/FlightDeck/Canvas/CanvasSnapshotSeal.swift Sources/FlightDeck/Canvas/CanvasBlobStore.swift \
  Sources/FlightDeck/Canvas/CanvasEngineCoordinator.swift Sources/FlightDeck/Canvas/CanvasBridge.swift \
  Sources/FlightDeck/Canvas/CanvasResourceHandler.swift Sources/FlightDeck/Canvas/CanvasProjectAccess.swift \
  Sources/FlightDeck/Canvas/CanvasProjectAdapter.swift Sources/FlightDeck/Canvas/CanvasAdapterConsent.swift \
  Sources/FlightDeck/Canvas/CanvasAdapterAlert.swift Sources/FlightDeck/Canvas/CanvasDelivery.swift \
  Sources/FlightDeck/Canvas/IntakeThreadInbox.swift Tests/CanvasNativeHost/main.swift -o "$out/host"
