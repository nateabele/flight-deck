#!/usr/bin/env bash
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd "$(dirname "$0")/.."
trial=$(mktemp -d /tmp/canvas-lifecycle-mutations.XXXXXX)
trap 'rm -rf "$trial"' EXIT
python3 - "$trial" <<'PY'
import pathlib,sys
source=pathlib.Path('Sources/FlightDeck/Canvas/CanvasEngineCoordinator.swift').read_text()
variants={'baseline':source,'authority':source.replace('guard enabled(), state != .disabled, lease == captured else','guard true else'),'lifecycle':source.replace('guard self.state == .replaying else','guard true else')}
for name,text in variants.items():
    if name!='baseline' and text==source: raise SystemExit('mutation did not match: '+name)
    (pathlib.Path(sys.argv[1])/(name+'.swift')).write_text(text)
PY
for variant in baseline authority lifecycle; do
  xcrun swiftc -swift-version 5 -parse-as-library -lsqlite3 \
    Sources/FlightDeck/Canvas/CanvasJSON.swift Sources/FlightDeck/Canvas/CanvasBlobStore.swift \
    Sources/FlightDeck/Canvas/CanvasStorage.swift Sources/FlightDeck/Canvas/CanvasSnapshotSeal.swift Sources/FlightDeck/Canvas/CanvasStorageEnvelope.swift \
    "$trial/$variant.swift" Tests/CanvasLifecycle/CanvasLifecycleHarness.swift -o "$trial/check"
  if "$trial/check"; then
    [ "$variant" = baseline ] || { echo "SURVIVED mutation: $variant"; exit 1; }
  else
    [ "$variant" != baseline ] || exit 1
    echo "KILLED mutation: $variant"
  fi
done
echo 'CANVAS LIFECYCLE MUTATIONS PASS'
