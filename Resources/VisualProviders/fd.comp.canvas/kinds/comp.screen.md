# comp.screen: one screen, as an interactive mockup

Make a mockup of the screen the plan describes, so the person planning can judge it before it is
built. Read `canvas-ops.md` in your draft folder for the file format and the kit.

1. Write `comp.ndjson`: one screen node per state the plan implies (the normal screen, and its
   empty, error or loading states when the plan mentions them), each built with a `stages` record,
   then one record that declares the screens and the sizes.
2. Sizes: `desktop` (1000 x 700, macOS-15-v2) for a Mac screen, `phone` (390 x 844, iPhone 15) for a
   phone screen, both when the plan says it runs on both. The default screen is the normal state.
3. Write `visual.json`: `{"title": "...", "caption": "...", "states": [<screen ids, default first>]}`.

Use real words from the plan for labels and values, never lorem ipsum. Give every element a
readable id (`settings-save`, not `n7`): pins and later edits find elements by id.
