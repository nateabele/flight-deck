# Apple-style kit recipes (apple-kit-1.3.0)

Use these types through the existing `canvas apply` operation API in commands.md.
Every child is a separate authored node with its own stable ID. Button `title` and
Text `text` are literal strings. AppKit names are aliases, not an Objective-C interpreter.

This complete command inserts a small local form under the initial root (substitute
CANVAS_ID and REVISION_FROM_STATUS as described in commands.md):

```sh
flightdeck canvas apply CANVAS_ID '{"eventId":"form-1","actorId":"producer","scopeId":"root","branchId":"main","baseRevision":"REVISION_FROM_STATUS","transactionId":"form-1","operations":[{"op":"setProps","nodeId":"root","set":{"osProfile":"macOS-15-v2","appearance":"light","accent":"#007aff"},"unset":[]},{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"form","type":"Form","props":{"style":"grouped"},"children":[]}},{"op":"insert","parentId":"form","beforeId":null,"node":{"id":"name-label","type":"Label","props":{"text":"Name","forId":"name"},"children":[]}},{"op":"insert","parentId":"form","beforeId":null,"node":{"id":"name","type":"TextField","props":{"placeholder":"Name","bindingId":"name"},"children":[]}},{"op":"insert","parentId":"form","beforeId":null,"node":{"id":"save","type":"NSButton","props":{"title":"Save","role":"default","action":"settings.save"},"children":[]}}]}'
```

`action` is a local event identifier. It cannot send to an agent, execute code, call a
native method, or invoke a shell command. Bindings retain local edits; they do not mutate
authored revisions. `captureValue` defaults to false. Secure values are excluded even if
capture is requested. State capture is covered in checkpoints.md and delivery in feedback.md.

Implemented families:

| Recipe | Important props / keyed parts |
|---|---|
| Button / NSButton | title, role normal/default/cancel/destructive; style bordered/borderless/plain |
| TextField / NSTextField | string value/defaultValue, placeholder, readOnly; roundedBorder/plain |
| SearchField / NSSearchField; SecureField / NSSecureTextField | Same field props; secure values remain private |
| TextEditor / NSTextView | Multiline string value/defaultValue; bordered/plain |
| Checkbox / NSCheckbox; Toggle / NSSwitch | checked/defaultChecked; Toggle switch/checkbox; author a separate Label with forId |
| RadioGroup | value; children RadioButton (NSRadioButton), each with title/value |
| Slider / NSSlider; Stepper / NSStepper | numeric value, min/max/positive step; Stepper includes an editable number |
| SegmentedControl / NSSegmentedControl | value, rounded/plain; keyed Segment children with title/value |
| Picker; PopUpButton / NSPopUpButton | value, menu; keyed Option children with text/value |
| ProgressView / NSProgressIndicator | numeric value, min/max, indeterminate; linear/circular |
| List / NSOutlineView | value, inset/sidebar/plain; keyed ListRow children with value/text or authored children |
| Table / NSTableView | value, inset/plain; keyed TableRow → TableHeader/TableCell children |
| Toolbar / NSToolbar; Sidebar; Window / NSWindow | Contained mock window chrome; Toolbar unified/plain |
| Sheet / NSSheet; Popover / NSPopover | open, dismissible; Escape dismisses locally; Popover edge top/bottom/leading/trailing |
| NavigationSplitView | Up to three authored panes; horizontal layout, columnVisibility all/detailOnly; hiding panes preserves their IDs and edits |
| VStack / NSStackView; HStack / NSSplitView; ZStack | Keyed layout children, numeric gap/padding/width/height |
| Text; Label; Form; GroupBox / NSBox | Text body/headline/title/caption/monospaced; Form grouped/plain |
| ScrollView / NSScrollView; DisclosureGroup/Summary; Divider; Spacer | Scroll axes vertical/horizontal/both; expanded; stable children |
| ManagedHTML | `html` (at most 256 KiB), `mode` fragment/document. Script-less sandboxed frame; see project.md |

Use `controlSize`: mini/small/regular/large, `enabled`, `appearance`: light/dark/system,
`accent`: six-digit #RRGGBB, and explicit `osProfile`: macOS-15-v2 or macOS-26-v2.
Default profile is macOS15; it does not silently track the running OS. Sizes and enabled
state inherit. `windowActive`, `reducedMotion`, `reducedTransparency`, `focused`, and
`pressed` support reference scenes; keyboard focus also works normally. Material effects
are approximations, and the macOS14 appearance has not been measured.

Layout lengths are finite numbers from 0 to 10000 (logical CSS pixels), not CSS strings.
Use alignment leading/center/trailing/stretch and distribution start/center/end/spaceBetween.
Unknown components, props, styles, upstream class names, arbitrary attributes, URLs and
executable handlers are refused with diagnostics. Markup is only accepted in a ManagedHTML node (project.md), and project code runs only in the isolated adapter.

For edits, retain the same node ID. Changing action metadata preserves a dirty compatible
control; changing type, bindingId, serializerVersion, or captureValue resets incompatible
state with a diagnostic. Changes to value/checked/valueReset override local edits; changes
to defaults preserve dirty edits. Picker options and list/table/segment rows must keep their
own IDs so scoped editing can address them. To send many small edits, use compact stream
records (commands.md). To reuse the user's project, see project.md.

Changed min/max/step/maxLength constraints preserve dirty values only when still valid.
An incompatible draft resets to the new authored/default value, clamped/snapped to the
numeric bounds/step or truncated to maxLength, with a reset diagnostic. Unchanged
constraints preserve in-progress editing. An explicit expanded change overrides local
disclosure expansion; unrelated patches preserve it. Slider fill follows its local value.

This release uses v2 profiles. v1 pins remain immutable and are not silently mapped to v2;
missing old resources/profiles produce explicit read-only/export/migration diagnostics.
Read [checkpoints](checkpoints.md) for implemented pinned-byte capture and subtree restore.
