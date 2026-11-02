# Canvas Task 0 spike results

Measured on m3, macOS 15.7.2, 2026-10-27. Paired run r15530.

**Hidden engine readiness and durable commit acknowledgments must not wait for requestAnimationFrame.** The offscreen engine booted in 140.50 ms; 20 SQLite-backed updates committed (2 ms storage-bridge p95), and five committed after a retained window closed (3 ms p95). All hidden rAF samples timed out after 100 ms. Zero windows were visible. Restart after terminating the owned web process took 59.23 ms; this is lifecycle evidence, not durable semantic replay or visible-paint timing.

Choose a bundled TS engine, native storage/authorization, separate unprivileged preview WKWebView, TypeScript 5.9.3/esbuild 0.28.2 build, and a bounded same-policy local stream. Puppertino is the provisional framework-neutral CSS foundation; the pinned MacVue Vue gallery supplies size/state comparisons. Full kit calibration remains Task 4.

The full report, source/license pins, commands, evidence references, limitations and unsuccessful attempts are in [Task 0 report](../../../.superpowers/sdd/2026-10-24-visual-companion-canvas/task-0-report.md). Executable fixtures and JSON/PNG evidence are under `Resources/Canvas/spike/`. Build with `./scripts/build-canvas.sh`; run WebKit only on the dedicated host using the report's command.

No legacy/model-token baseline, foreground-paint budget, complete native gallery, durable replay or full security/IME matrix was measured. These are open validation work, not implicit passes.
