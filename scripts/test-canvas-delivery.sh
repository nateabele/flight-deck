#!/usr/bin/env bash
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd "$(dirname "$0")/.."
# Foundation-only fake delivery checks: no app/window/agent/socket/account access.
mkdir -p build/canvas-delivery
xcrun swiftc -swift-version 5 -parse-as-library -lsqlite3 \
  Sources/FlightDeck/Canvas/CanvasJSON.swift Sources/FlightDeck/Canvas/CanvasStorageEnvelope.swift \
  Sources/FlightDeck/Canvas/CanvasStorage.swift Sources/FlightDeck/Canvas/CanvasSnapshotSeal.swift Sources/FlightDeck/Canvas/CanvasBlobStore.swift \
  Sources/FlightDeck/Canvas/CanvasDelivery.swift Sources/FlightDeck/Canvas/IntakeThreadInbox.swift Sources/FlightDeck/Canvas/CanvasEngineCoordinator.swift \
  Sources/FlightDeck/Agents/Codex/CodexRPC.swift Sources/FlightDeck/Agents/Codex/CodexPeerInbox.swift Sources/FlightDeck/Agents/PeerMessageEnvelope.swift \
  Tests/FlightDeckTests/CanvasDeliveryChecks.swift Tests/FlightDeckTests/CanvasDeliveryCodexChecks.swift Tests/FlightDeckTests/CanvasDeliveryIntakeChecks.swift \
  Tests/CanvasDelivery/CanvasDeliveryHarness.swift -o build/canvas-delivery/harness
build/canvas-delivery/harness
