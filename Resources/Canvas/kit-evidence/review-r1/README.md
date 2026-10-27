# Task4 review fix round 1 evidence

Base `e3461499a3650e2494029056e7ea3f555d41d233`; fixes R1–R7. Kit `apple-kit-1.1.0`, renderer `canvas-renderer-2.1.0`, engine implementation `canvas-engine-1+kit-1.1.0`; explicit profiles `macOS-15-v2` and `macOS-26-v2`.

Production CSS SHA-256: `086da62b04a644271a57622242831d18878ff77357cf1a35a8fbf300e68f51fd`. All three new measurement JSON files contain this exact hash. The historical evidence in the parent directory uses the released 1.0 CSS and is stale for this version.

- `red.log`: 11 focused browser failures against the reviewed bundle. The initial min test also changed the authored value; its final fixture isolates the min change. The remaining three constraint cases and all other findings failed directly.
- `green-focused.log`: 11 focused passes, 16.7s. `browser.log`: final 34 passes, 14.4s, including the 13 original renderer regressions and an additional compatible-constraint preservation case.
- `engine.log`: 57 passes, 2369.45ms. `typecheck.log`: tsc PASS.
- `assets.log`: actual Debug/Release asset phases byte-identical; disposable bundle reproduces resource pins; changed CSS under the same version rejected even with lock update.
- `webkit.log`: m3 run r15928, production WK lifecycle/process replay PASS with the updated fixed resource allowlist. Pre-existing Swift Sendable warnings retained.
- `native.log`: m3 run r15923, one dedicated-screen slider run (24 rows, 0.906s measurement loop) plus headless full geometry (480 rows, 0.605s); both zero failures and zero visible windows after teardown. These times exclude fixture compilation, screenshot generation and delegation overhead.
- `geometry-26.log`: local headless geometry only, 480 rows, 4.796s measurement loop, zero failures and zero visible windows. Each full matrix also measures 12 button title widths.
- `slider-metrics-15.json` (r15914) and `slider-metrics-26.json`: native offscreen cell geometry. Raw knob rectangles include paint/focus extents and are NOT the white painted thumb core.
- `slider-mac15/paint.json`: quantitative matched opaque light-active 1x comparison, white RGB core threshold >0.98, no alpha mask. All four core widths/heights agree within 1 logical pixel; all four tracks are blue left of the half-value thumb and unselected on the right. Local value0.8 and its fill ratio survive a compatible renderer patch in actual WK (measurement JSON `sliderInteraction`). Screenshots include both appearances, active/inactive/disabled and 1x/2x; only light-active 1x core/track samples are the quantitative raster gate.
- `gallery.zip`: standalone current-version gallery with CSS and notices, for sharing/export.

macOS26 painted core dimensions were measured from retained native matched-background PNGs (16×12, 18×14, 20×16, 24×20); v2 encodes these rather than raw cell rectangles. This is calibration evidence, not current-version macOS26 visible raster acceptance. The historical current-OS offscreen captures remain incomplete/stale. Current macOS26 visible raster/focus coverage remains Task11. No universal fidelity percentage, per-control focus equivalence, composite pixel equivalence or material equivalence is claimed. No local GUI, full Flight Deck app, model turn, live-account install or subagent was used.

Log copies normalize trailing whitespace only; original command output remains in the /tmp log paths during this session.
