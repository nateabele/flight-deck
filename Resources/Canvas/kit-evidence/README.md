# Task 4 kit evidence — 2026-10-27

**Historical 1.0.0 evidence below.** Current review-round-1 kit 1.1.0/v2-profile evidence
is in [review-r1](review-r1/README.md). CSS changed: the original raster/geometry archives
are not current acceptance evidence. Fresh geometry and a focused slider paint gate are
retained separately; current-OS visible raster/focus still belongs to Task11.

The runtime is `apple-kit-1.0.0`, renderer `canvas-renderer-2.0.0`, with explicit
`macOS-15-v1` / `macOS-26-v1` profiles. This evidence distinguishes layout checks,
reference captures, and unsupported effects. It is not a universal visual-fidelity score.

| Evidence | Conditions and result |
|---|---|
| `native-metrics-m3.json`, `native-metrics-current-os.json` | Parent probes: 80 geometry rows each, zero visible windows; raw frames and alignment insets retained. These probes alone are not fidelity acceptance. |
| `macOS15-visible/measurements.json` | Dedicated m3, macOS 15.7.2, `flightdeck run --screen`, run r15897. 480 comparisons (10 controls × 4 sizes × 2 appearances × 6 states), zero failures. Height/width/x max deltas 0 / 0.015625 / 0 logical pixels, y max 0.5; font delta 0. Stepper width explicitly excluded. Twelve additional Button title widths pass within 1px (max 0.828125). Fixture duration 3.767003 seconds, not an app-update performance benchmark. |
| `macOS15-visible/*.png` | Matched opaque #f6f6f6 / #292929 backgrounds; sRGB, explicit 1x/2x pixel output. Active/inactive, disabled, selected, pressed and focus reference scenes. Native AppKit table/list, text editor, progress, toolbar/window, sheet and popover references also retained. No snapshot gaps. Zero windows left visible. CSS hash is in measurements.json. |
| `macOS26-geometry/measurements.json` | Current OS 26.5.1; zero visible windows. Final generalized Button padding, inherited control fonts and 12 additional titles validated along with 480 geometry rows. No new raster capture requested in this bounded gate; fixture duration 9.837492s. Height/width/x max deltas 0 / 0.015625 / 0; y max 0.5, font delta 0. |
| `macOS26-offscreen/measurements.json`, `*.png` | Session 80576: 480 geometry comparisons passed, native inactive references and one successful WK 1x raster retained. WK inactive 2x snapshot exceeded its 5s deadline, so subsequent WK rasters were skipped. Native references include both scales and contained composite controls. No local window was shown, ordered front or activated. This raster run predates the final generalized Button-padding correction; the later geometry-only result is authoritative for final dimensions. |
| `gallery.zip` | Standalone local HTML/JS/CSS gallery with runtime notices. Extract and open gallery/index.html. No native bridge, Node runtime, CDN, project JS or account access is required. |

The matrix targets native **alignment** rectangles, never raw macOS15 button frames.
Inputs and selection controls use the same explicit fonts and imposed widths. Checkbox
bezel dimensions exclude a title; use a separately authored Label. Configured min/max
steppers differ from the parent's unconfigured geometry probe: their measured height is
20pt on macOS15 and 26pt on macOS26 at all four requested sizes. The web Stepper is an
editable number with browser spin buttons, so its width is intentionally not an NSStepper
match. Button padding is derived from native system-font advance and chrome measurements
for every title; no reference-title width is stamped onto generated controls.

The expanded y-position gate caught a fixture error: AppKit alignment insets were measured
before insertion into a flipped parent. Controls are now attached before measurement.
No tolerance was loosened. Translucent native bezels are compared on an opaque matched
background; an alpha>=128 mask would measure text and is not used.

Visual/effect gaps remain explicit:

- Native Liquid Glass, refraction, vibrancy/window-server blending, traffic lights,
  titlebar drag/resize services and real modal-window behavior are not reproduced by
  contained HTML previews. Reduced transparency uses solid fills.
- CSS `focused` and `pressed` props are synthetic reference presentation. The dedicated
  native focus scene actually focuses the regular text field; it is not evidence of
  native responder equivalence for every control. Keyboard behavior is separately tested.
- Current-OS visible raster/focus coverage remains a Task11 gate. The local offscreen
  snapshot timeout is retained, and no retry loop or local foreground fallback was used.
- macOS14 has not been measured. The baseline profile is explicitly macOS15.
- Scoped historical UI-state capture/restore belongs to Task5; private values are excluded
  by default and secure values are always excluded.

Puppertino's pinned unmodified MIT CSS starts the cascade; Flight Deck owns calibration
and semantic wrappers. Task0 MacVue regular Button=24px fits current macOS26 but misses
macOS15's 20px alignment height, and its mini font is 10px versus native 9px. Those metrics
do not justify replacing the framework-neutral baseline or shipping Vue. See
`../third-party/Puppertino/provenance.json` and shipped `production/NOTICES.txt`.

Final verification: 51 engine/catalog/resource/asset tests and 22 browser tests pass
(including all 13 original renderer regressions). Debug/Release asset manifests are identical;
an unchanged disposable build reproduces the same bytes, and a same-version CSS mutation is
refused even with --update-kit-lock. Actual production WK lifecycle/resource/isolation checks
and the canonical skill validator pass. Retained logs normalize only ANSI color escapes and
trailing whitespace. No full app or iOS build is claimed.
