#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture_tmp=$(mktemp -d /tmp/flightdeck-kit-assets.XXXXXX)
trap 'result=$?; if [ "$result" -ne 0 ]; then for log in "$fixture_tmp"/*.log; do [ -f "$log" ] && tail -20 "$log" >&2; done; fi; rm -rf "$fixture_tmp"' EXIT
# Use the actual Debug/Release asset phase. No Xcode app launch or vendor build is needed.
if [ "${1:-}" != "--immutable-only" ]; then
CONFIGURATION=Debug ./scripts/build-canvas-production.sh > "$fixture_tmp/debug.log" 2>&1
cp Resources/Canvas/production/manifest.json "$fixture_tmp/debug-manifest.json"
CONFIGURATION=Release ./scripts/build-canvas-production.sh > "$fixture_tmp/release.log" 2>&1
cmp "$fixture_tmp/debug-manifest.json" Resources/Canvas/production/manifest.json
echo "Debug/Release asset phase: byte-identical"
fi
# Exercise the immutable-version rejection in a disposable copy, without editing live sources.
cp -R Resources/Canvas/src Resources/Canvas/third-party "$fixture_tmp/"
cp Resources/Canvas/build-production.mjs Resources/Canvas/package.json Resources/Canvas/tsconfig.json Resources/Canvas/kit-lock.json Resources/Canvas/kit-releases.json "$fixture_tmp/"
# Copy the locked package layout, including tsconfig: omitting it changes class-field
# emit and is not a reproduction of the production build.
cp -R Resources/Canvas/node_modules "$fixture_tmp/node_modules"
node --experimental-strip-types "$fixture_tmp/build-production.mjs" > "$fixture_tmp/copy.log" 2>&1
printf '\n.kit-immutable-regression{color:red}\n' >> "$fixture_tmp/src/kit/native-overrides.css"
if node --experimental-strip-types "$fixture_tmp/build-production.mjs" --update-kit-lock > "$fixture_tmp/refusal.log" 2>&1; then
  echo 'KIT ASSETS FAIL: same-version CSS mutation was accepted' >&2; exit 1
fi
if ! rg -q 'Immutable version changed: builtin.kit.css@' "$fixture_tmp/refusal.log"; then
  cat "$fixture_tmp/refusal.log" >&2; exit 1
fi
echo 'KIT ASSETS PASS: copied bundle reproducible; same-version CSS mutation refused even with --update-kit-lock'
