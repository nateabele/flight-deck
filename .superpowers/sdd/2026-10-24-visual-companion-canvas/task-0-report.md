# Task 0 report — measured spike and build decisions

2026-10-27, `feat/canvas-ts-engine`, isolated worktree `/private/tmp/flightdeck-canvas-20261027`. Only spike/build artifacts were changed. No production Swift model/integration and no subagents. Native exploration remained with the parent.

## Decision that unblocks the engine

**Ready and durable commit acknowledgments must be independent of requestAnimationFrame.** Offscreen and closed-window WKWebView executed JS, SQLite storage replies and DOM updates, while every sampled rAF timed out after 100 ms. A hidden view must not become `engine_not_ready` solely because paint is suspended. Publish a committed revision after its durable acknowledgment; expose renderer-applied and visible next-frame acknowledgments separately, tagged with engine lease/revision. Do not wait for paint to acknowledge CLI mutations. Visible-paint latency still needs a visible dedicated-host measurement.

Use one app-hosted trusted TS writer in a retained WKWebView. Swift owns storage, authorization, lease/sequence/envelope checks and native actions; TS owns semantic trees/history/replay. Runtime mutation requires a ready engine; report `engine_not_ready` while loading/replaying, refuse revoked writers, and apply bounded backpressure. This spike does not implement the production coordinator or semantic engine.

Use a **separate unprivileged preview WKWebView**, not a shared privileged frame. Give it no native handlers or tokens, a nonpersistent store, a resource allowlist and network blocking; validate all events crossing back to the trusted shell. Keep native handler main-frame/owner/lease checks even with this separation. The prototype proves the tested handler/resource isolation, not security against arbitrary future adapters or a compromised WebKit process.

## Measured evidence

Primary evidence: `Resources/Canvas/spike/evidence/result.json`, summarized in `summary.json`. Gallery PNGs are in that directory; `build.json` records build hashes. Successful paired run **r15530** on **m3**, macOS **15.7.2 (24G325)**, arm64, default `/Applications/Xcode.app` SDK **15.1 / Xcode 16.1**. Host discovery also reported Xcode 26.3 installed; this run did not use it. The harness ran under `flightdeck run --on m3 --screen`; no local foreground GUI and no Flight Deck/DerivedData app launch occurred.

| Scenario | Samples | Boot/restart | Storage round-trip p95 | rAF |
|---|---:|---:|---:|---|
| Never attached to an app window | 20 | 140.50 ms | 2 ms | 20/20 timed out |
| Retained after hidden NSWindow close | 5 | — | 3 ms | 5/5 timed out |
| Web-process termination then reload | 2 | 59.23 ms | 0 ms at timer resolution | 2/2 timed out |

Each scenario rendered 1,000 keyed sibling nodes and preserved input `dirty local`, selection 2–5, and DOM focus across accepted updates. Storage round-trip includes JS/native IPC and a synchronous SQLite transaction (`WAL`, `synchronous=FULL`); it is not an isolated fsync measurement. Millisecond WebKit timer resolution explains zeros. The 100 ms frame timeout deliberately spaces operations; these samples are not a throughput benchmark or visible-render p95. Single lifecycle samples do not establish a population boot/restart p95.

There were **zero visible windows** after offscreen execution. AppKit/WebKit created one internal `TUINSWindow`; claiming zero NSWindow objects would be false. The harness uses prohibited activation policy and never orders a window front.

SQLite-backed fixture append replies arrived only after COMMIT. Duplicate request returned original sequence before stale-sequence checking; changed fingerprint, revoked lease and non-main-frame requests were rejected. These are fixture checks, not the complete production validation matrix. Each lifecycle scenario resets the fixture journal: **process restart was measured, durable semantic replay was not**. PID termination uses test-only private `_webProcessIdentifier` lookup followed by SIGKILL of that owned process; no private API belongs in production.

Preview-authored JS reported no storage handler or supplied token, and could not read a nonallowlisted bundle path or HTTPS resource, before and after navigation. Actual kit pages loaded from the allowlisted custom scheme. `handlerAfterNavigation` stayed false. No shell token is injected in the fixture, so this is absence-of-capability evidence, not attempted theft of a real app token. Broad navigation, file exfiltration, iframe/worker and adapter attack matrices remain integration tests.

## Tooling and streaming ruling

Choose **TypeScript 5.9.3 + esbuild 0.28.2**, npm lockfile and strict TS checking, targeting Safari 17. No Vite dev server, HMR server or Node runtime in the app. The bundled engine is plain IIFE JS; Vue 3.5.44 and `@macvue/core` 0.1.0 are gallery comparison dependencies, not semantic-engine dependencies. No reconciler package is selected: the spike uses a tiny keyed DOM update to establish stable-input feasibility; production reconciliation remains TS-owned and must cover IME, bindings, reset reports and scoped restore.

`./scripts/build-canvas.sh` executes clean `npm ci --ignore-scripts`, typecheck, bundle and three Node framing tests. Two builds produced byte-identical asset manifests on Node v26.11.0/npm 11.20.0. Node >=22.17 is the declared build requirement; the minimum version was not independently exercised. Integrity-pinned npm tarballs and SHA-256 source archives make inputs explicit. Build outputs go to ignored `Resources/Canvas/dist`; `manifest.json` gives resource paths/content hashes. The probe resource handler checks the path allowlist; production must also enforce immutable resource hashes and MIME/CSP policies.

The native probe accepts one **4096-byte bounded NDJSON pipe request**, split across writes by `drive-probe.py`. Malformed and 4097-byte input exit with refusal before WebKit launch. A valid probe command causes sequential TS commands with one native append/reply in flight. This is an executable fixture local-control transport, **not the production Unix socket or authorization policy**. The three Node tests cover partial UTF-8/JSON, oversize reset, and invalid JSON. They do not substitute for native bridge tests.

Parent integration evidence says current local control handles attributed, scoped requests but has no demonstrated incremental stream extension. Choose a bounded same-policy canvas stream rather than assuming one legacy request can carry an indefinite NDJSON stream: preserve local caller/session/capability checks, cap frames and pending appends, acknowledge committed sequence/revision, and reject partial lines. Final CLI framing and native scope tests belong to integration. Do not introduce a separate unauthenticated listener based on this pipe fixture.

## UI kit comparison and provisional choice

Use **Puppertino as provisional CSS baseline behind Flight Deck-owned semantic controls**; retain MacVue as the richer size/state reference. This is an integration-cost decision, not a visual-accuracy win. Puppertino avoids requiring Vue for the built-in renderer; MacVue has useful explicit sizing but targets a different OS theme. Task 4 owns calibration and may revise this choice from a matched reference gallery.

Pinned inputs and retained MIT notices:

- Puppertino `71faf544f9815355d525c77d4af7f1ae32d5ce3c`: archive of `dist/css` and LICENSE. No upstream JS helpers, fonts, images or icon assets imported.
- MacVue npm `@macvue/core@0.1.0`, upstream gitHead `611498cf113b8ceed4de7fe84030f9d092671c66`: source/tokens archive and LICENSE. Actual gallery mounts Vue components from the locked npm distribution. Later fetched HEAD `7a9cc21515e3522e63d91d70690a94eecec50564` is not the gallery input.
- Exact archive/license SHA-256 values are in `spike/vendor/provenance.json`; transitive package integrity is in `package-lock.json`. System font stacks are used; Apple fonts/SF Symbols are not redistributed. Archives are comparison fixtures, not a blanket asset-license approval.

Actual WKWebView galleries cover light/dark, enabled/disabled; MacVue additionally mini/small/regular/large buttons, fields, checkboxes, switches and sliders. Screenshots at reported devicePixelRatio 2 are retained. HTML button bounds (CSS px) in light and dark were:

| Kit | Mini | Small | Regular/default | Large |
|---|---|---|---|---|
| MacVue | 37.58 × 16, 10px font | 45.67 × 20, 11px | 61.73 × 24, 13px | 61.73 × 28, 13px |
| Puppertino | not exercised | not exercised | 78.41 × 35.78, 17.6px | not exercised |

AppKit rounded `NSButton(title: "Save")` `sizeToFit` frame bounds were mini 40×16, small 54×27, regular 64×32, large 62×40 in both appearances. **These frame bounds include AppKit layout/insets; native fixture font remains its default 13pt. They are not calibrated visible-bezel comparisons.** Native reference has buttons only, no screenshot/interaction gallery. MacVue's explicitly Tahoe-oriented source and Sequoia host cannot establish same-theme fidelity. Puppertino includes browser-native checkbox/range fallbacks in this small fixture; it is not its full catalog. Puppertino dark behavior was captured under dark NSAppearance, but explicit per-kit dark-theme parity was not established.

Acceptance tolerances proposed for Task 4: compare visible control bounds within 1 CSS px at 1x/2x and typography/baselines within 1 px only after matching OS/theme/font/control-size and bezel-vs-frame conventions; report control-specific deltas, not a universal accuracy percentage. No tolerance pass is claimed here. Focused/pressed/selected interaction, keyboard/IME, accent variants, active/inactive windows, reduced-transparency overrides, 1x scale, toolbar/sidebar/sheets and optional glass/refraction are **unmeasured**. Host reduced motion/transparency were both false; accent was recorded only as a system color description. Optional effects remain unsupported pending actual WebKit checks; use solid/blur fallbacks without an identity claim.

## Explicit gaps and unsuccessful attempts

No live legacy Visual Companion creation/revision or agent turn was run. There is no measured legacy latency, emitted model-token baseline, tool/model time or claimed token reduction. Selective restore is unsupported by the legacy comparator, not a fabricated speedup. The 10,000-event/100-checkpoint recovery budget is unmeasured. Full replay, crash-between-commit-and-ack recovery, lease coordinator/readiness failures, multiwriter exclusion, rollback and IME require subsequent engine/integration tests.

m3 r15509 failed compilation because a redundant SQLite module map conflicted with the SDK. Removed it; the SDK supplies SQLite3. r15512/r15513 crashed in Swift's async `evaluateJavaScript` bridge when JS returned undefined under this SDK. Explicit non-undefined completion values fixed it. A debugger attempt r15515 stalled and was cancelled; no debugger success is claimed. r15517 then completed the core probe; r15530 added bounded pipe checks and confirmed zero visible windows. r15530 artifact fetch refused an already-input result file (it must return via diff/apply); the exact completed result JSON was recovered from the run log, not invented. Earlier PNGs are from successful r15517 with identical gallery code/assets.

## Reproduce

1. `./scripts/build-canvas.sh` (build tools only; three tests).
2. Inspect `flightdeck host ls` / `host info m3`, then `flightdeck run --on m3 --screen --include Resources/Canvas/dist -- bash Resources/Canvas/spike/run-webkit.sh`.
3. Read stdout stages/result; retrieve changed evidence through `flightdeck diff RUN` and selectively apply. A `--fetch` pattern matching files already present in the synced input is refused by delegation. Never launch Flight Deck from DerivedData. The standalone CanvasSpike bundle lives only in ignored `spike/.build` and is executed on m3.

The fixture SQLite database is disposable and ignored. The Swift harness is intentionally not production storage: SQL quoting is fixture-only; native storage must use bound statements, a complete canonical request fingerprint, real owner/capability checks, durable dedup/snapshot/blob/outbox contracts and explicit migration. Neither prototype gallery nor harness should be wired directly into the shipping app.
