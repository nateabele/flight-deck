# Canvas player export sample

A real `export-checkpoint --player` export, used by the phone tests (`CompPlayerViewerTests`, `VisualLoaderTests`) to run
the canvas player in the phone's own viewer configuration. Wave 2 stream E.

## What it is

The flow comp of the canvas player's browser tests (`Resources/Canvas/browser/player-fixture.ts`, `exportFlowComp`):

- three screens, `home`, `settings` and `about`, and two viewports, `phone` (390 wide, the default) and `desktop`;
- `navigate` on a Button (`home-go` to settings, `settings-back` and `about-back` to home), a ListRow (`home-row` to
  about) and a disabled Button (`home-off`);
- a Toggle and a TextField on home, and a TextField on settings whose captured value is `Grace` (its prop says `Ada`);
- a ManagedHTML node on about (`<p id="managed">managed content</p>`), drawn as `<iframe sandbox="" srcdoc>`.

The canvas engine made every byte with `engine.exportCheckpoint('flow-r1', { player })`: the plan's pages, its pinned
assets and its `checkpoint.json`. That is the same call `flightdeck canvas export-checkpoint … --player` makes. The export
holds `player.html` and `index.html`, a byte-identical copy of it, and `checkpoint.json` records `player:{entry: player.html,
index: index.html, script, document, format}`. `FILES` lists the 16 files and `SHA256SUMS` pins them. `testTheSampleIsTheRealPlayerExportWithItsPinnedHashes` checks both.

## How it was made

Made on 2026-11-03 from `feat/canvas-player` at `288beced` (engine `canvas-engine-1+recovery-1.3.1`, renderer
`canvas-renderer-2.6.1`, kit `apple-kit-1.4.0`), with `npm ci` already run in that worktree's `Resources/Canvas`:

```
node --experimental-strip-types Tests/CanvasWebKit/player-export-sample/make.mts \
  <the feat/canvas-player worktree>/Resources/Canvas
cd Tests/CanvasWebKit/player-export-sample && shasum -a 256 $(cat FILES) > SHA256SUMS
```

Once the player is on master, leave out the argument and the script uses this repo's `Resources/Canvas`. When the
player's output changes, run both commands again and commit the new files and hashes together.
