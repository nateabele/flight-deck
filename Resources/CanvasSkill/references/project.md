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
- `isolated-web` runs the project's own prebuilt web components in a separate, unprivileged web view. See
  the next section. It needs `"confirm":true` and a `buildDir`, and the user's approval in a Flight Deck prompt.

A choice other than the default records `project.manifest` (the exact manifest bytes) and
`project.adapter` as resources, and the choice itself durably. The reply has their `refs`. Put them
in a node's `resourceRefs` if a checkpoint should pin them. After a restart the canvas still shows
which adapter was selected, with its approximation label, but never restarts project code on its own.

## Run the project's own components (isolated-web)

```sh
flightdeck canvas apply CANVAS_ID '{"kind":"project.adapter","adapter":"isolated-web","manifestHash":"HASH","confirm":true,"buildDir":"dist"}'
```

Use this only when the user wants to see their real components. Ask which build folder to run: it must
already be built, and it must hold an `fd-adapter.json`. Nothing is built or installed, and nothing runs
until this call. The folder is a prebuilt static bundle inside the canvas's own project. It runs in its own
web view with no access to Flight Deck: no file, no network (only the fixture responses its
`fd-adapter.json` declares), no navigation away, no native calls.

`"confirm":true` is not the user's consent. The first time a canvas selects a build, the reply is the error
`adapter_consent_required` and Flight Deck shows the user a prompt naming the project, the build folder and the
bundle hash. Nothing has run. Tell the user to answer it, then send the same call again. `adapter_consent_denied`
means they cancelled: do not retry on your own, ask them first. A rebuilt build has a new hash and asks again. The
build you select is pinned: files that change or appear afterwards are refused until you select the build again.

`fd-adapter.json`:

```json
{"schemaVersion":1,"name":"Orders dashboard","entry":"index.html",
 "fixtures":[{"path":"/api/orders","status":200,"contentType":"application/json","file":"fixtures/orders.json"}],
 "capabilities":{"stateCapture":true,"perControlHistory":false}}
```

The bundle exposes `window.flightdeckAdapter.handle(requestJSON)`, which answers each request with a
reply JSON (mount, apply, capture, restore, dispose) and renders nodes with `data-fd-node="NODE_ID"`.
Author nodes whose `type` is a component name the bundle knows, for example
`{"op":"add","to":"root","id":"orders","type":"OrdersTable"}`. These do not render in the built-in kit,
so use them only while this adapter runs. A checkpoint of such a document needs each custom type registered
with `project.register` first.

The reply has the adapter's `capabilities` and `refs` (the manifest, the build output hashes and the adapter).
Inline scripts are blocked: the build must use script files. There is no history comparison view for this
adapter. `{"kind":"project.adapter","adapter":"builtin-kit"}` stops it and returns to the built-in preview.
If the adapter's web process dies, it is mounted again at the committed revision. You do not need to do anything.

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
Scripts run only in the isolated project adapter's own web view, never in this frame.
