#!/usr/bin/env bash
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd "$(dirname "$0")/.."
# Run through `flightdeck run --on <dedicated Mac> --screen -- ./scripts/test-canvas-webkit.sh`.
# This standalone harness uses the production host files and never launches the terminal app.
# CANVAS_WEBKIT_OUT and CANVAS_WEBKIT_FLAGS let a release-style harness be built on one Mac and run on another, for the
# navigation-delegate gate: e.g. CANVAS_WEBKIT_OUT=build/canvas-webkit-release CANVAS_WEBKIT_FLAGS="-O -target arm64-apple-macos14.0".
out=${CANVAS_WEBKIT_OUT:-build/canvas-webkit}
mkdir -p "$out"
# The canvas host files import IntakeKit (CanvasArtifact names comp checkpoints through CanvasCompFiles), so the
# harness links it as a static module built here. IntakeKit depends only on system frameworks.
intake_sources=()
while IFS= read -r f; do intake_sources+=("$f"); done < <(find Sources/IntakeKit -name '*.swift' | sort)
# shellcheck disable=SC2086
xcrun swiftc -swift-version 6 -parse-as-library ${CANVAS_WEBKIT_FLAGS:-} -module-name IntakeKit -emit-module \
  -emit-module-path "$out/IntakeKit.swiftmodule" -emit-library -static -o "$out/libIntakeKit.a" "${intake_sources[@]}"
# shellcheck disable=SC2086
xcrun swiftc -swift-version 5 -parse-as-library ${CANVAS_WEBKIT_FLAGS:-} -I "$out" -L "$out" -lIntakeKit \
  -framework AppKit -framework WebKit -framework Virtualization -framework Network -lsqlite3 \
  Sources/FlightDeck/Canvas/CanvasJSON.swift Sources/FlightDeck/Canvas/CanvasStorageEnvelope.swift \
  Sources/FlightDeck/Canvas/CanvasDelivery.swift Sources/FlightDeck/Canvas/IntakeThreadInbox.swift \
  Sources/FlightDeck/Canvas/CanvasCheckpointExport.swift Sources/FlightDeck/Canvas/CanvasSnapshotter.swift Sources/FlightDeck/Intake/Canvas/CanvasArtifact.swift Sources/FlightDeck/Intake/Canvas/CanvasAttachmentPicker.swift \
  Sources/FlightDeck/Canvas/CanvasStorage.swift Sources/FlightDeck/Canvas/CanvasSnapshotSeal.swift Sources/FlightDeck/Canvas/CanvasBlobStore.swift \
  Sources/FlightDeck/Canvas/CanvasEngineCoordinator.swift Sources/FlightDeck/Canvas/CanvasBridge.swift \
  Sources/FlightDeck/Canvas/CanvasResourceHandler.swift Sources/FlightDeck/Canvas/CanvasWindow.swift \
  Sources/FlightDeck/Canvas/CanvasProjectAccess.swift Sources/FlightDeck/Canvas/CanvasProjectAdapter.swift Sources/FlightDeck/Canvas/CanvasAdapterConsent.swift Sources/FlightDeck/Canvas/CanvasAdapterAlert.swift \
  Sources/FlightDeck/Canvas/CanvasWebView.swift Tests/CanvasWebKit/CanvasWebKitHarness.swift \
  Tests/CanvasWebKit/CanvasFeedbackWebKit.swift Tests/CanvasWebKit/CanvasProjectWebKit.swift Tests/CanvasWebKit/CanvasAdapterWebKit.swift Tests/CanvasWebKit/CanvasAdapterCasesWebKit.swift Tests/CanvasWebKit/CanvasSnapshotWebKit.swift Tests/CanvasWebKit/CanvasAttachmentWebKit.swift Tests/CanvasWebKit/CanvasDelegatesWebKit.swift Tests/CanvasWebKit/CanvasAcceptanceWebKit.swift Tests/FlightDeckTests/CanvasDelegateProbe.swift Tests/CanvasWebKit/CanvasGuiWebKit.swift Tests/FlightDeckTests/CanvasGuiDriver.swift Tests/FlightDeckTests/CanvasDeliveryChecks.swift \
  -o "$out/harness"
if [ "${1:-}" != "--build-only" ]; then "$out/harness" "$@"; fi
