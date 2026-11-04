# Canvas operations for comps

A comp is a Flight Deck canvas document. You do not run any command: you write the document as
canvas NDJSON into `comp.ndjson` in your draft folder, and Flight Deck streams it into the canvas,
saves it as this revision, exports it and takes its pictures.

## The file

One JSON object per line, each ending in a newline. Each line is one record:

```json
{"id":"r1-shell","ops":[{"op":"add","to":"root","id":"home","type":"VStack","props":{"gap":12,"padding":24}}]}
```

- `id` is the record's id. Start every id with the revision, `r<n>-`, and never reuse one. A record
  that was already applied is skipped, so the same file can be sent again safely.
- `ops` is a list of operations, applied in order. Every operation must leave a valid document.

| op | fields |
|---|---|
| add | `to` (parent id), `id`, `type`, `props`, `kids` (nested nodes, or a string for a text node), `before` (sibling id) |
| set | `id`, `props` to set, `unset` (names to remove) |
| text | `id`, `text`, for a `text` node |
| move | `id`, `to`, `before` |
| del | `id` |

To build a whole screen at once, send one `stages` record; Flight Deck splits it into skeleton,
content and polish, so the screen appears as it is built:

```json
{"id":"r1-home","stages":{"to":"root","tree":{"id":"home","type":"VStack","props":{"gap":12,"padding":24},"kids":[{"id":"home-title","type":"Text","props":{"text":"Settings","style":"title"}},{"id":"home-save","type":"Button","props":{"title":"Save","role":"default"}}]}}}
```

A tree has at most 512 nodes. Node ids are 1 to 64 letters, digits, `-` or `_`, and stay the same
for the life of the comp: a later revision, a pin and a human's text edit all find an element by its id.

## Screens and sizes

The comp's **states** are its screens and its **sizes** are viewport profiles. Declare both on the
root, in the last record, after the screen nodes exist:

```json
{"id":"r1-declare","ops":[{"op":"set","id":"root","props":{"screens":[{"id":"home","label":"Home"},{"id":"home-empty","label":"Empty"}],"viewports":[{"id":"desktop","profile":"macOS-15-v2","width":1000,"height":700},{"id":"phone","profile":"iPhone 15","width":390,"height":844}],"defaultScreen":"home","defaultViewport":"desktop"}}]}
```

- A screen is a node directly under the root (not the root, not inside another screen).
- Screen and viewport ids are unique ignoring case. No screen and viewport pair may make the same
  `<screen>-<viewport>` name as another pair.
- A comp with no declaration cannot be saved.

## The kit

Use the built-in Apple-style kit. Unknown types, props and styles are refused.

| Type | Props |
|---|---|
| VStack, HStack, ZStack | `gap`, `padding`, `width`, `height` (numbers), `alignment` leading/center/trailing/stretch, `distribution` start/center/end/spaceBetween |
| Text | `text`, `style` body/headline/title/caption/monospaced |
| Label | `text`, `forId` |
| Button | `title`, `role` normal/default/cancel/destructive, `style` bordered/borderless/plain |
| TextField, SearchField, SecureField | `placeholder`, `value`, `readOnly` |
| TextEditor | `value` |
| Checkbox, Toggle | `checked` |
| RadioGroup (with RadioButton children) | `value`; each RadioButton `title`, `value` |
| Picker, PopUpButton (with Option children) | `value`; each Option `text`, `value` |
| SegmentedControl (with Segment children) | `value`; each Segment `title`, `value` |
| Slider, Stepper | `value`, `min`, `max`, `step` |
| ProgressView | `value`, `indeterminate` |
| List (with ListRow children), Table (TableRow, TableHeader, TableCell) | `value`; rows `text`, `value` |
| Form, GroupBox, ScrollView, Divider, Spacer | `style` grouped/plain (Form) |
| Window, Toolbar, Sidebar, NavigationSplitView, Sheet, Popover | mock window chrome |

On any node: `controlSize` mini/small/regular/large, `enabled`, `appearance` light/dark/system,
`accent` (`#RRGGBB`), `osProfile` macOS-15-v2 or macOS-26-v2. Lengths are numbers (logical pixels).
Strings are data: there are no scripts, handlers or links.

## A later revision

When you change a comp that already has revisions, the canvas still holds the newest one. Write only
the change, by id: `set` and `text` to change what is there, `add` and `del` for new or removed
elements, and declare screens again only if they changed. The previous revision's document is in its
`export/checkpoint.json` (`document.nodes`), which names every id.

A human may have edited the text of the comp by hand. Keep their words unless you were asked to
change them.
