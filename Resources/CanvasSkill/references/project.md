# Project tokens, components, adapters and HTML

The built-in kit works with no project tooling. Use this reference only when the user's project
should shape the mockup. Every call below is a `canvas apply` command (see commands.md); the
JSON has a `kind` and no event ID, and it returns data, not a revision.

## Discover, read only

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"project.discover"}'
```

The app lists and reads bounded files in the project of the tab that created the canvas. It
never runs project code, never runs a package manager and never installs anything. A Tailwind
config or a theme module is reported as `not_executed`, not evaluated. Folders such as
`node_modules`, `dist`, `build`, `Pods` and `.build` are skipped. Credentials and `.git` are
not readable. Symbolic links are never followed.

The reply has `compact` (names and counts only), `hash`, `platform` (`web`, `native`, `mixed`,
`unknown`), `truncated`, `stats` and the first `diagnostics`. Keep `compact` in context and ask
for details on demand. A second discovery re-reads only files whose size or time changed.
`{"kind":"project.discover","refresh":true}` starts cold.

## Query on demand

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"project.component","name":"Button"}'
flightdeck canvas apply CANVAS_ID '{"kind":"project.tokens","prefix":"color","limit":20}'
```

`project.component` returns the path, framework, typed props and file hash. `project.tokens`
returns tokens (`tokenKind` filters color, dimension, font, shadow, other) and `kitProps`: the
only mapping onto the kit, an `accent` color. Set it yourself on a node with `accent`.

## Native projects: recipes on the HTML kit

For SwiftUI and AppKit sources the scan maps declared views onto kit components. A recipe is
a tree of kit types with literal labels. It is not native execution: custom drawing, modifiers
and logic are left out, and a custom view without a recipe becomes a group box labeled
`(unmapped)`.

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"project.recipe","name":"SettingsPane","prefix":"pane"}'
```

The reply has `node`, a compact node tree. Put it in a stream record:
`{"id":"pane-1","ops":[{"op":"add","to":"root", ...node}]}`.

## Choose an adapter explicitly

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"project.adapter","adapter":"project-tokens","manifestHash":"HASH"}'
```

- `builtin-kit` is the default. It records nothing.
- `project-tokens` is the built-in kit with the project accent color. It is labeled an
  approximation, and the label shows in the canvas status line.
- `native-recipes` uses recipes on the HTML kit, labeled as not native execution.
- `isolated-web` would run the project's own components in a separate unprivileged web view.
  It needs `"confirm":true` and an installed adapter. This build installs none, so it is refused
  with `adapter_unavailable`. Do not work around that: project code never runs in the canvas shell.

A choice other than the default records two resources: `project.manifest` (the exact manifest
bytes) and `project.adapter`. The reply has their `refs`. Put them in a node's `resourceRefs`
if a checkpoint should pin them.

## Register files so a checkpoint can pin them

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"project.register","tokens":["src/theme.css"],"components":["Button"]}'
```

Each file becomes an immutable resource named `project.tokens:PATH` or `project.component:NAME`.
Its version is the content hash. The reply has `refs`. Add them to a node's `resourceRefs`. A
changed file registers as a new version, and a restore that depends on the older one is blocked
with a dependency conflict. Registering the same bytes twice does nothing new.

## Managed HTML

A `ManagedHTML` node shows markup you provide, as an explicit escape hatch:

```json
{"id":"legacy","type":"ManagedHTML","props":{"html":"<h1>Hello</h1>","mode":"fragment","height":200}}
```

`mode` is `fragment` or `document`. The markup is at most 256 KiB. It shows in a sandboxed frame
with no script permission and no network. Scripts, inline handlers and `javascript:` links do
not run. Changing `html` reloads the frame, and the render reports `managed HTML reloaded`.
Other prop changes keep it. The node is one commentable element; the markup inside is not.
`{"kind":"html.analyze","html":"..."}` tells you the mode and what would be blocked.
Running scripts needs an isolated project adapter, which is not installed.
