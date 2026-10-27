# Task 4 implementation report

Status: implementation complete; all listed final gates GREEN. Parent spec/quality review remains independent.

- Worktree: `/private/tmp/flightdeck-canvas-20261027`
- Branch: `feat/canvas-ts-engine`
- Base: `e41abf3f50c13ca7fe49bbd6864a093b308cc13f`
- Head: `e3461499a3650e2494029056e7ea3f555d41d233`
- No subagents; no installed Flight Deck swap/launch, local foreground GUI, physical-phone run, real model turn or live-account install. Project deployment target and Swift mode unchanged; FleetKit untouched.

## Completed scope

TS `src/kit/{catalog,controls,layout,bindings,state}.ts`, profiles and resource hooks supply Button/NSButton, text/search/secure fields/editor, checkbox/radio/toggle, slider/stepper, segments/popup, progress, lists/tables, toolbar/sidebar/window, sheet/popover and layout/text. AppKit aliases are semantic recipes, never an Objective-C interpreter. Unknown props/styles/components and unsafe attributes/URLs refuse the full render plan. Strings use textContent/DOM properties. All 13 M1 renderer regressions remain.

Light/dark/system appearance, explicit macOS15/macOS26 profiles, accent, control sizes, enabled, focus, pressed, selected, inactive-window and reduced preferences are implemented. Radio, segment/list/table selection, spinbox/range/popup and Escape interaction stay local. Bindings attach once per stable DOM entry and read current action/binding/serializer/privacy metadata. Authored rows/cells/options/segments retain individual IDs. Compatible dirty values/caret/selection/scroll/disclosure survive patches; incompatible bindings/types/serializers/privacy or explicit values reset with diagnostics. Secure values never serialize; other values are excluded by default.

The production manifest/native allowlist now has 11 assets. Kit CSS is preview-only; the shell/history stylesheet is separate. Production bundles include no Vue/MacVue runtime or Node requirement. Canonical managed skill references add only implemented basic apply recipes and retain initial commands/opt-in/discovery contracts.

## Task5 dependency/byte integration

`src/kit/resources.ts` exposes `createBundledKitReader`, `captureKitResources`, `kitDependencyReferences`, `componentResource`, and exact existing Resource/ResourceReference-shaped pins. The seven raw resources cover CSS, catalog, both profiles, renderer, engine implementation and notices. The main-frame-only, lease/enablement-checked `bundledResource` native method reads only fixed allowlisted, hash-verified bundle files. It grants neither preview bridge authority nor arbitrary file access.

`pin.resource.hash` is the FD-C14N-1 semantic dependency hash. `pin.blobHash` is SHA256 of exact raw bytes for native `putBlob`/`getBlob`. They are deliberately different. Task5 must store the returned bytes and verify putBlob's result against blobHash, retaining catalog bytes for derived component resources and the appropriate profile/style/implementation dependencies. `captureKitResources` also returns aggregate semantic dependencyHash. Checkpoint creation, restoration/history, manifests-as-blobs and missing-version read-only UX remain Task5; no Swift checkpoint logic was created.

`kit-lock.json` captures the complete first-release manifest. `kit-releases.json` freezes ID/version-to-byte/dependency hashes; the build rejects same-version changes even with --update-kit-lock. Initial uncommitted calibration drafts were replaced before freezing the first committed release; no previously committed/released version was rewritten. Future releases must bump affected versions, append ledger entries explicitly, retain old entries and make migration/missing-version behavior explicit.

## Licensing/provenance

Puppertino is the selected framework-neutral CSS baseline: MIT, Edgar Pérez, commit `71faf544f9815355d525c77d4af7f1ae32d5ce3c`. The actual imported buttons.css/forms.css and LICENSE are unmodified extracts from Task0's archived source. `third-party/Puppertino/provenance.json` records source/archive/file hashes. The build verifies them. Runtime NOTICES retains Puppertino plus actual zod and @noble/hashes licenses. Standalone gallery distribution includes notices too.

MacVue 0.1.0 remains comparison-only. Task0's 24px regular button fits macOS26 but misses macOS15's 20px alignment height; its mini font 10px differs from native 9px. No measured evidence justified replacing Puppertino or shipping Vue. No Apple font files, SF Symbol files, upstream JS or external image files were redistributed; CSS inline geometric masks retain upstream MIT provenance.

## RED evidence

- Initial catalog fixture failed ERR_MODULE_NOT_FOUND; complete browser gallery failed unsupported_component Window against M1.
- Exact prop/style refusal and late invalid-node fixtures cover every catalog recipe/alias; positive coverage covers every supported style and contextual part.
- Native macOS15 calibration initially exceeded ±1px for checkbox/popup/stepper sizes. Empty-title checkbox geometry, browser select minimum-height overrides and configured stepper profiles were corrected; no assertion was weakened.
- Exact resource byte hook failed in actual WK with kitResourceStatus undefined before native/TS wiring.
- Release-ledger fixture failed ENOENT before the immutable ledger existed.
- Self-review RED: Button had a reference-title-only width, clicks through keyed child labels emitted no action, substituted resource roles/versions passed validation, and mini font size was absent for radio/editor/container recipes. Each was fixed with targeted assertions.
- Expanded native x/y check caught measuring alignment insets before insertion into a flipped parent; attach-before-measure fixed the reference fixture, without changing tolerances.
- Disposable build-copy check initially omitted tsconfig, changing class-field emit and hashes; corrected fixture includes the complete package/config layout. An intentional CSS mutation under the same version is rejected even with --update-kit-lock.

## Commands and results

Final command counts and exact retained logs are appended after verification. Commands used:

```sh
npm --prefix Resources/Canvas run typecheck
npm --prefix Resources/Canvas run test:engine
npm --prefix Resources/Canvas run test:browser
./scripts/test-canvas-kit-assets.sh
./scripts/test-canvas-kit-assets.sh --immutable-only
node Resources/Canvas/build-kit-gallery.mjs
./scripts/test-canvas-kit.sh --geometry-only
flightdeck run --on m3 --screen --include build/canvas-kit/gallery --fetch 'build/canvas-kit/evidence-mac15/*' -- ./scripts/test-canvas-kit.sh --gui
flightdeck run --on m3 --screen --include Resources/Canvas/production -- bash -c './scripts/test-canvas-webkit.sh; result=$?; rm -f build/canvas-webkit/harness; exit "$result"'
/tmp/fdcanvas-kit-validator/bin/python /Users/me/.codex/skills/.system/skill-creator/scripts/quick_validate.py Resources/CanvasSkill
git diff --check
```

The existing WK lifecycle harness compiles the real native host files and checks offscreen readiness, opaque frame/native refusal, all seven resource bytes, commit-before-ack, close/reopen single writer, actual WebContent process loss/replay, dedup and disabled reads. Standalone fixtures avoid a full terminal app launch. Debug and Release asset-phase scripts are exercised directly; no full Xcode app/iOS build is claimed.

## Geometry/raster limits

Detailed evidence: `Resources/Canvas/kit-evidence/README.md`, original parent metric JSON, per-OS measurement JSON/PNG and standalone gallery.zip. Comparison uses native alignment rectangles, local matched fonts, opaque #f6f6f6/#292929 backgrounds and sRGB 1x/2x output. An alpha>=128 mask is never used to measure translucent native bezels.

Both OS geometry gates cover 480 rows (10 controls × 4 sizes × 2 appearances × 6 requested states), plus 12 additional Button titles; actual current-OS native window state remains inactive, never relabeled active. Stepper width is excluded because the web recipe includes an editable number. The parent's unconfigured large macOS15 stepper yielded unusable zero geometry; configured min/max native controls measure 20pt on macOS15 / 26pt on macOS26 at every requested size.

Retained current-OS offscreen run 80576 recorded one successful WK 1x raster and a 5s 2x timeout, then skipped subsequent WK snapshots. No headless raster retry loop or local foreground fallback was used. Later current-OS final geometry was checked without requesting raster. Active/reference raster work ran only through dedicated m3 --screen. Current-OS visible raster/focus matrix remains Task11.

Native Liquid Glass, window-server vibrancy/refraction, traffic-light/titlebar services and real modal behavior are unsupported effects of contained HTML previews. CSS focus/pressed props are synthetic; native focus reference actually focuses the regular text field, not every control. Native composite captures are qualitative references rather than a complete pixel-equivalence gate. macOS14 remains unmeasured. No universal fidelity/accuracy percentage is claimed. History/private-state persistence, actual agent delivery and project JS are intentionally future tasks.

## Self-review

Reviewed source validation, attribute/style allowlists, whole-plan preflight/IME behavior, dirty-state compatibility, listener freshness, ancestor enabled state, local keyboard interaction, version substitution/corruption refusal, exact-byte/native authority boundaries, packaging/license scope, canonical recipes and evidence provenance. No source changes outside Task4-owned paths are staged; independent parent review is still required.

## Final GREEN results

- TypeScript typecheck: PASS.
- Engine/catalog/resource/asset suite: **51 tests, 51 passed**, 4.585619209s runner duration.
- Headless Chrome browser suite: **22 tests passed**, including every original **13 renderer regressions**, 58.8s Playwright duration.
- Final dedicated m3 reference + production native WK: run **r15897**, both PASS. Reference **480 rows, 0 failures**, plus **12 additional Button title widths**. Max tested width delta 0.015625px / y delta 0.5px; 12-title max width delta 0.828125px. Reference fixture **3.7670029401779175s**. Raster snapshots: 24 matched 1x/2x WK images with corresponding native images, no snapshot gaps, actual active/inactive recorded, zero visible windows after cleanup. Composite native captures retained separately.
- Final current-OS geometry-only reference: **480 rows, 0 failures**, plus **12 titles**; **9.837491989135742s**, zero visible windows, no raster requested. Current visible raster/focus remains Task11.
- Debug/Release production asset phases: byte-identical manifests; disposable complete package/config reproduces exact pins; intentional same-version CSS mutation rejected even with --update-kit-lock.
- Canonical skill quick_validate: PASS (PyYAML installed only in a temporary validator venv; no live account files touched).
- git diff --cached --check: PASS.

Retained logs: `Resources/Canvas/kit-evidence/logs/{typecheck,engine,browser,assets}-green.log`, `native-m3-green.log`, `native-current-geometry-green.log`, and focused RED logs. Logs normalize only color escapes/trailing whitespace. Final screenshots/measurement JSON and gallery.zip are committed under kit-evidence. No full app/iOS build or current-OS visible raster acceptance is claimed.

Image/registered-image rendering was not added as optional scope; unknown Image recipes still diagnose explicitly. Task5 checkpoint/history, Task7 actual agent delivery, Task9 project JS and Task11 broader fidelity remain outside this commit. No required Task4 implementation work remains; parent review may identify follow-up corrections.

## Commit and worktree

- Final head: `e3461499a3650e2494029056e7ea3f555d41d233`
- Base remains `e41abf3f50c13ca7fe49bbd6864a093b308cc13f`.
- 164 owned paths committed; worktree clean. No active task commands remain.
- The two unmodified pinned CSS sources are force-tracked because the existing nested dist/ ignore pattern otherwise excludes them. A narrowly scoped third-party .gitattributes preserves upstream trailing spaces while keeping normal whitespace checks for owned sources.

## Exact owned files in commit

- `Resources/Canvas/browser/kit.spec.ts`
- `Resources/Canvas/browser/server.mjs`
- `Resources/Canvas/build-kit-gallery.mjs`
- `Resources/Canvas/build-production.mjs`
- `Resources/Canvas/kit-evidence/README.md`
- `Resources/Canvas/kit-evidence/gallery.zip`
- `Resources/Canvas/kit-evidence/logs/assets-green.log`
- `Resources/Canvas/kit-evidence/logs/browser-green.log`
- `Resources/Canvas/kit-evidence/logs/button-label-red.log`
- `Resources/Canvas/kit-evidence/logs/button-width-red.log`
- `Resources/Canvas/kit-evidence/logs/engine-green.log`
- `Resources/Canvas/kit-evidence/logs/font-size-red.log`
- `Resources/Canvas/kit-evidence/logs/native-current-geometry-green.log`
- `Resources/Canvas/kit-evidence/logs/native-m3-green.log`
- `Resources/Canvas/kit-evidence/logs/release-ledger-red.log`
- `Resources/Canvas/kit-evidence/logs/resource-api-red.log`
- `Resources/Canvas/kit-evidence/logs/resource-version-red.log`
- `Resources/Canvas/kit-evidence/logs/typecheck-green.log`
- `Resources/Canvas/kit-evidence/macOS15-visible/full-gallery.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/measurements.json`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-composites-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-composites-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-active-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-active-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-disabled-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-disabled-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-focus-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-focus-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-inactive-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-inactive-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-pressed-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-pressed-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-selected-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-dark-selected-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-active-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-active-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-disabled-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-disabled-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-focus-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-focus-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-inactive-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-inactive-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-pressed-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-pressed-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-selected-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-light-selected-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-popover-content-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-popover-content-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-sheet-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-sheet-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-window-toolbar-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/native-window-toolbar-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-active-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-active-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-disabled-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-disabled-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-focus-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-focus-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-inactive-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-inactive-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-pressed-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-pressed-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-selected-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-dark-selected-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-active-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-active-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-disabled-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-disabled-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-focus-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-focus-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-inactive-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-inactive-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-pressed-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-pressed-2x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-selected-1x.png`
- `Resources/Canvas/kit-evidence/macOS15-visible/webkit-light-selected-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-geometry/measurements.json`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/measurements.json`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-composites-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-composites-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-active-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-active-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-disabled-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-disabled-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-focus-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-focus-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-inactive-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-inactive-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-pressed-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-pressed-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-selected-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-dark-selected-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-active-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-active-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-disabled-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-disabled-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-focus-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-focus-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-inactive-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-inactive-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-pressed-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-pressed-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-selected-1x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-light-selected-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-popover-content-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-popover-content-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-sheet-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-sheet-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-window-toolbar-dark-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/native-window-toolbar-light-2x.png`
- `Resources/Canvas/kit-evidence/macOS26-offscreen/webkit-light-inactive-1x.png`
- `Resources/Canvas/kit-evidence/native-metrics-current-os.json`
- `Resources/Canvas/kit-evidence/native-metrics-m3.json`
- `Resources/Canvas/kit-lock.json`
- `Resources/Canvas/kit-releases.json`
- `Resources/Canvas/package.json`
- `Resources/Canvas/production/NOTICES.txt`
- `Resources/Canvas/production/canvas.css`
- `Resources/Canvas/production/kit-catalog.json`
- `Resources/Canvas/production/kit-manifest.json`
- `Resources/Canvas/production/kit.css`
- `Resources/Canvas/production/macOS-15-v1.json`
- `Resources/Canvas/production/macOS-26-v1.json`
- `Resources/Canvas/production/manifest.json`
- `Resources/Canvas/production/preview.html`
- `Resources/Canvas/production/preview.js`
- `Resources/Canvas/production/shell.js`
- `Resources/Canvas/src/kit/bindings.ts`
- `Resources/Canvas/src/kit/catalog.ts`
- `Resources/Canvas/src/kit/controls.ts`
- `Resources/Canvas/src/kit/layout.ts`
- `Resources/Canvas/src/kit/native-overrides.css`
- `Resources/Canvas/src/kit/profiles.ts`
- `Resources/Canvas/src/kit/resources.ts`
- `Resources/Canvas/src/kit/state.ts`
- `Resources/Canvas/src/kit/tokens.css`
- `Resources/Canvas/src/renderer/dom.ts`
- `Resources/Canvas/src/renderer/plan.ts`
- `Resources/Canvas/src/renderer/state.ts`
- `Resources/Canvas/src/shell.ts`
- `Resources/Canvas/test/fixtures/kit-gallery.ts`
- `Resources/Canvas/test/fixtures/kit.ts`
- `Resources/Canvas/test/kit-assets.test.ts`
- `Resources/Canvas/test/kit.test.ts`
- `Resources/Canvas/third-party/.gitattributes`
- `Resources/Canvas/third-party/Puppertino/LICENSE`
- `Resources/Canvas/third-party/Puppertino/dist/css/buttons.css`
- `Resources/Canvas/third-party/Puppertino/dist/css/forms.css`
- `Resources/Canvas/third-party/Puppertino/provenance.json`
- `Resources/Canvas/third-party/README.md`
- `Resources/CanvasSkill/SKILL.md`
- `Resources/CanvasSkill/references/commands.md`
- `Resources/CanvasSkill/references/kit.md`
- `Sources/FlightDeck/Canvas/CanvasBridge.swift`
- `Sources/FlightDeck/Canvas/CanvasResourceHandler.swift`
- `Sources/FlightDeck/Canvas/CanvasWebView.swift`
- `Tests/CanvasKit/NativeReferenceGallery.swift`
- `Tests/CanvasWebKit/CanvasWebKitHarness.swift`
- `docs/ARCHITECTURE.md`
- `docs/CANVAS.md`
- `docs/HANDOFF.md`
- `docs/superpowers/plans/2026-10-24-visual-companion-canvas.md`
- `scripts/test-canvas-kit-assets.sh`
- `scripts/test-canvas-kit.sh`


## Review fix round 1 — R1 through R7 (2026-10-27)

Base/head before fixes: `e3461499a3650e2494029056e7ea3f555d41d233`. Branch `feat/canvas-ts-engine`, worktree `/private/tmp/flightdeck-canvas-20261027`. The fix head is the commit containing this appended section (reported to the controller after commit); the owned file list is available with `git show --name-only HEAD`. This section supersedes initial implementation acceptance claims only where explicitly updated below. Independent rereview is pending.

Read the complete Kuhn review. Bounded fixes: R1 rejects overflowing numeric ranges and nonfinite derived progress max/value/ratio during whole-plan preflight, preserving earlier siblings and last-good UI state. R2 group navigation respects defaultPrevented and only acts on the focused direct choice; nested editors retain native keys. R3 changed constraints reset incompatible dirty numeric/text values to a prepared normalized authored fallback, with `constraints changed: incompatible dirty value`; compatible drafts survive. Checks cover min/max/step/maxLength; maxLength is integer-only. Unchanged constraints retain editing drafts. R4 nested appearance scopes now use normal token inheritance and explicit light/dark/system overrides. R5 adds bounded NavigationSplitView with up to three stable authored panes and all/detailOnly visibility; hidden panes retain keyed edits. R6 paints local slider fill through input/keyboard and patches, with measured per-profile/size track and thumb-core dimensions. R7 explicit expanded patches reset authored disclosure state with a diagnostic, while unrelated patches preserve local expansion.

No optional recipe registry, history or Swift semantic logic was added. Only the native fixed resource filename allowlist changed in app Swift. Canonical kit recipes document the new mapping and reset policy. Pinned vendor code, notices and licensing are unchanged in this fix round; no Apple font/Symbol files were added. Parent owns the review's recipe-discovery/Task9 and upstream asset-permission questions.

Immutable release handling: appended seven 1.1 resource records; the seven released 1.0 records are unchanged and tested against a retained fixture. Kit is `apple-kit-1.1.0`, renderer `canvas-renderer-2.1.0`, engine implementation `canvas-engine-1+kit-1.1.0`, profiles `macOS-15-v2`/`macOS-26-v2`. No released version was rewritten. The current resolver rejects old unavailable descriptors explicitly rather than silently upgrading them. Existing Resource/ResourceReference and exact-byte export hooks remain intact: semantic dependencyHash and raw SHA-256 blobHash remain distinct. Task5 must store exported pinned bytes for unavailable historical versions; this round adds no checkpoint logic. Build guard still rejects same-version byte changes even with `--update-kit-lock`.

### Commands and observed gates

Logs, JSON, PNGs and the standalone gallery are retained under `Resources/Canvas/kit-evidence/review-r1/`; its README states exact CSS hash, measurement methods, timings and limitations.

1. `npm --prefix Resources/Canvas run test:browser -- --grep 'R[1-7] '` against reviewed bundle: **11 RED** (`red.log`), then **11 GREEN / 16.7s** (`green-focused.log`). The initial min test also changed authored value; the final fixture isolates min alone. Other constraint cases and all other findings failed directly. Final suite includes an extra compatible-constraint case.
2. `node --experimental-strip-types Resources/Canvas/build-production.mjs --record-kit-release --update-kit-lock`: PASS; appends new pins, preserves released records.
3. `npm --prefix Resources/Canvas run typecheck`: PASS (`typecheck.log`). `npm --prefix Resources/Canvas run test:engine`: **57/57 PASS / 2369.45ms** (`engine.log`). `npm --prefix Resources/Canvas run test:browser`: **34/34 PASS / 14.4s**, including all 13 original renderer regressions (`browser.log`). Whole-plan atomicity regression remains GREEN.
4. `node Resources/Canvas/build-kit-gallery.mjs`; `./scripts/test-canvas-kit.sh --build-only`: PASS. `./scripts/test-canvas-kit.sh --geometry-only`: local headless macOS26 **480 rows + 12 button titles PASS**, 4.796s measurement loop, zero visible windows (`geometry-26.log`).
5. Native cell probe compiled with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc -swift-version 5 -parse-as-library -framework AppKit Tests/CanvasKit/SliderMetrics.swift -o /tmp/canvas-slider-metrics`; executed locally headless and on m3 (r15914). JSON retained. Native white core dimensions were separately measured from retained matched native PNGs; raw knobRect is not a paint-size proxy.
6. After delegate skill and host/recipe discovery: `flightdeck run --on m3 --screen --include build/canvas-kit/gallery --fetch 'build/canvas-kit/slider-mac15/*' --fetch 'build/canvas-kit/geometry-mac15/*' -- bash -c './scripts/test-canvas-kit.sh --gui --sliders-only && DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc -swift-version 5 -parse-as-library -framework AppKit Tests/CanvasKit/SliderPaintMetrics.swift -o /tmp/canvas-slider-paint-r1 && /tmp/canvas-slider-paint-r1 build/canvas-kit/slider-mac15 > build/canvas-kit/slider-mac15/paint.json && ./scripts/test-canvas-kit.sh --geometry-only'`: **r15923 PASS**. Slider 24 rows, 0.906s; all four quantitative light-active 1x core widths/heights within 1 logical pixel, correct filled/unfilled track samples; actual WK value/fill0.8 survives compatible patches. Full macOS15 matrix **480 rows + 12 titles**, 0.605s, zero failures. Zero visible windows after teardown. One bounded GUI run, no whole-GUI retries. Times exclude compile/delegation/capture overhead.
7. `./scripts/test-canvas-kit-assets.sh`: PASS (`assets.log`), actual Debug/Release asset build phase byte-identical, disposable package reproduces pins and same-version mutation rejected.
8. `flightdeck run --on m3 --screen --include Resources/Canvas/production -- bash -c './scripts/test-canvas-webkit.sh; result=$?; rm -f build/canvas-webkit/harness; exit "$result"'`: **r15928 CANVAS WEBKIT PASS** (`webkit.log`), real production resource/lifecycle/process-termination replay. Existing Sendable warnings retained.
9. `/tmp/fdcanvas-kit-validator/bin/python /Users/me/.codex/skills/.system/skill-creator/scripts/quick_validate.py Resources/CanvasSkill`: **Skill is valid**. `git diff --check`: PASS. Qartez narrow reads/context and full-root impact used for source inspection before central modifications.

Fresh geometry matrices and slider captures contain the final production CSS SHA-256; historical 1.0 geometry/raster artifacts are explicitly stale for 1.1. Quantitative paint comparison uses an opaque matched background and RGB core thresholds, never an alpha>=128 bezel mask. Inactive native bezels require matched backgrounds. macOS26 visible raster/focus acceptance and complete per-control keyboard/focus/material/composite equivalence remain unproven and reserved for Task11. No fabricated aggregate fidelity acceptance. No subagents, local GUI, DerivedData app launch, full-app build, physical phone, live model turn or account installation. No running test jobs remain after these gates.
