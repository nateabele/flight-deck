# Plan architecture view

Approved by the maintainer on 2026-11-12 ("Looks good. Tone down the brightness and saturation of the green and red by 10% and ship it"). The approved mockup is `2026-11-12-plan-architecture-view-mockup.html` in this folder. It is interactive: its JavaScript parser and viewer are the reference behaviour for this spec.

## 1. What it is

A Flight Control plan can carry an **architecture block**: a hierarchical diff of the code the plan changes. It shows:
- inline in the plan, where the plan's text puts it, on the Mac and on the phone;
- in the Mac's task inspector (the sidebar where task details show), cut down to the entries the selected task cites, with a "This task / Whole plan" switch.

The plan stays plain text. The block is a fenced code block whose info string is `fd-arch`:

````
```fd-arch
* packages/server
  + src/resources/module/paginator.mts
    + func parse(raw: Record<string, unknown>) → PaginationConfig | null
      + z.object().safeParse()
```
````

## 2. Markup

One entry per line. Indentation (spaces) gives nesting: a line is the child of the nearest line above it with less indentation. Tabs count as 4 spaces. Blank lines are ignored.

**Mark** (first character, followed by one space):

| Mark | Meaning |
|---|---|
| `+` | added |
| `-` | removed |
| `*` | modified |
| `>` | renamed or moved. The text is `old → new` (also accept `->`). |
| none | unchanged context: the parent of a change, or a call kept for orientation. Drawn greyed. |

**Comment.** Text after ` — ` (also accept ` -- `) is the entry's optional comment. The agent instructions say a comment is written only where it says something the line itself cannot.

**Levels.** package › module › (type | function | class | const …) › (member | method) › (parameters, return, calls).
- A line with no kind keyword at the top level is a **package** (a path). A top-level line whose last path component has a file extension is a **module** directly (a repo with no packages).
- A line with no kind keyword under a package is a **module** (a path).
- **Kind keywords** (the first word): `class struct enum interface protocol type func function method init const let var field case extension trait impl`. `function` is the same as `func`. The keyword is shown as the kind label, in the language's own word.
- Under a type or class, a line with no keyword is a **member** (`name: Type`, or `name: Old → New` for a changed type).
- `params:` (alone on its line) under a function or method opens its **parameter changes**: one child line per added, removed or modified parameter (`+ page?: number`, `- legacy: boolean`, `* params: Params → Params & PageParams`).
- `returns: Old → New` under a function or method is a **changed return type**.
- `calls:` (alone on its line) under a function or method opens its **calls that leave the module**. Under an *added* function, call lines may sit directly under it without `calls:`: a keyword-less child of a function or method that ends in `)` is a call.
- Anything else under a function or method is a call.

**Tolerance.** The parser never throws. A line it cannot place (bad indentation, unknown mark) becomes a context entry at the nearest level and the block still draws. A fence that is not closed runs to the end of the plan, like any fenced block.

**Entry key.** Each package, module and symbol (type, function, class, const, method) has a stable key that tasks cite:
- a module: its path as written (the `new` side of a move), for example `src/resources/module/cache.mts`;
- a symbol: `<module path>#<name>`, where the name is the first identifier of the line after the keyword (`executeAction`, `ResourceCache`, `Client.list`), and a method nested in a class is `<module path>#<Class>.<method>`;
- a package: its path.
A key that matches nothing in the plan's block is ignored when drawing (never an error at draw time).

## 3. Drawing (both platforms)

The viewer is one view, used inline in the plan, in the inspector and on the phone. Its behaviour matches the mockup:

- **Header:** an icon, "Architecture" (omitted where space is tight, as in the inspector), and the tally `+N −N ●N →N` counted over the entries currently shown (all entries when there is no filter; the task's entries when scoped). A count of 0 is not shown.
- **Filter field** and **expand all / collapse all** buttons (⌥⌘→ / ⌥⌘← on the Mac when the viewer has focus).
- **Chips:** Added, Removed, Modified, Moved. Each one on narrows the tree to that kind of change. They combine (OR) with each other and with the filter text (AND).
- **Rows:** a disclosure triangle (only when the row has children), a mark badge (`+` green, `−` red, `●` orange, `→` purple, `·` grey for context), the kind label in small grey text, the name or signature in monospace, then the comment in italic secondary text.
  - Removed entries are red and struck through.
  - A move shows `old` struck through and grey, then `→`, then `new`.
  - A changed type (`name: Old → New`) shows Old struck through and grey, then `→`, then New in orange.
  - **A modified function's signature folds in its parameter changes:** an added parameter in green, a removed one in red and struck through, a modified one in orange. A changed return type shows Old struck through and New in orange. The parameter lines are also listed under a small "PARAMETERS" heading when the row is open.
  - Calls are listed under a small "CALLS OUT OF MODULE" heading.
  - A **closed** row with children shows the counts of the changes under it at its right edge (`+3 −2 ●1 →1`).
  - In the plan (not in the task-scoped inspector), a module or symbol row cited by tasks shows a chip per task (its shown id, for example `T-4`). Clicking one selects that task in the inspector (Mac). On the phone the chips show and do nothing.
- **Opening:** inline in the plan, the block opens to the module level (packages and modules open, symbols closed). In the inspector, everything is open. Clicking a triangle opens or closes a row; ⌥-click opens or closes the whole branch. A double click on a row toggles it.
- **Filtering** keeps every entry that matches, plus its ancestors, and opens the ancestors of matches. The filter matches the name or signature and the comment, case-insensitive, and highlights the matched text. When nothing matches, the viewer says `Nothing matches "<text>".` with a "Clear the filter" button, never an empty frame.
- **Long names** wrap at `/` and `.` before they wrap mid-word.
- **Dark mode** is supported (system colours).

**Colours.** Added and removed use the system green and red with **brightness and saturation each multiplied by 0.9** (The maintainer: "Tone down the brightness and saturation of the green and red by 10%"). The adjustment is applied in HSB to the resolved system colour of the current appearance, so it holds in light and dark mode. Modified is the system orange; moved is the system purple. Badge backgrounds are the same colour at low alpha, as in the mockup. These colours are the architecture view's own; `TaskChangeTone` and every other view keep their colours.

## 4. Where it shows

- **Mac plan editor:** an `fd-arch` block is drawn as the viewer laid over the block's hidden source lines, the way tables and `fd-visual` blocks are drawn. Editing the plan's text with the source showing works as it does for a code block. Selecting text across the block, copying and Find in the plan treat the block's source text as text.
- **Mac task inspector:** a section "Architecture" after the description, shown only when the plan has an `fd-arch` block. It holds the switch "This task | Whole plan" (default This task) and the viewer, scoped to the selected task's cited entries: an entry shows when it or any of its ancestors is cited, and the ancestors of shown entries show as context. A task that cites nothing shows "This task cites no entries." with the switch still offering Whole plan. With no task selected, the inspector's summary does not show the view.
- **Phone plan reader:** an `fd-arch` fence draws the same viewer (filter, chips, open/close; no task selection). It is gated by a capability flag in the intake detail, like `visuals`; without the flag (an older Mac) the fence stays the plain code block it always was.

## 5. Tasks cite entries

- A created task carries an optional `archRefs: [String]` (entry keys), the same way it carries `visualRefs`. Storage is additive: old change sets and tasks load unchanged; a missing field is "cites nothing".
- The change-set validator keeps only refs that match a key in the plan's `fd-arch` block(s), and drops the rest with a note, as it does for visual refs. A plan with no block drops every ref.
- The round prompts:
  - **Plan rounds:** when the plan changes code, the plan carries one `fd-arch` block in its approach section that follows the grammar above. It lists every package, module and symbol the plan adds, removes, modifies or moves; parameter changes under `params:`; return-type changes; calls that leave the module (never calls inside the module, never unchanged calls except as context). Comments only where they add something the line cannot say. Keep the block current in every round that changes the approach.
  - **Task rounds (encode):** each `createTask` sets `archRefs` to the keys of the entries it implements (null when the plan has no block). A `replace` with null keeps the current refs, as with `visualRefs`.
- The inspector reads a task's refs from the same place it reads its other fields.

## 6. Out of scope

- Generating the block from code analysis (the agent writes it).
- Editing the block through the viewer (it is edited as plan text).
- Task chips selecting a task on the phone.

## Errata: implementation

Slice A (the model and tasks citing entries). Where it differs from, or fills in, the text above:

- **Kind keywords** are the spec's list only. The mockup's parser also took `package` and `module` as keywords; they are not, so a path is a package or module by position.
- **Anything keyword-less under a function, method or init is a call** (spec §2), where the mockup made one that did not end in `)` a member. A keyword line under a function stays a symbol. Keyword-less under a call is a call.
- **A module's key is its full path from the repo root.** A module directly under a package is `<package path>/<module path>` (a doubled slash at the join is collapsed; a moved package or module uses its new side), so `src/index.ts` in `packages/a` and in `packages/b` are two keys, e.g. `packages/server/src/resources/module/cache.mts#executeAction`. A top-level module (no package) keeps its own path. This replaces §2's "its path as written"; the round prompt tells agents to write a module's path relative to its package.
- **Nesting is capped at 64 levels** (`ArchOutline.maxDepth`, and the same in `PlanArchKeys`). A line indented past it becomes a leaf child of the deepest open entry, so no walk over the tree can overflow a small thread stack.
- **A changed type** (`name: Old → New`) splits at the first top-level `": "` and the first top-level arrow after it; a function type (`cb: (x: X) -> void`, old type starting with `(`) is a type, not a change. A whitespace-only filter query is no filter.
- **Keys** follow the spec, not the mockup: a package has a key (its path), and a call has none. Any keyword kind has a key; one nested in a type is `<module>#<Type>.<name>` (not doubled when the name already starts with `<Type>.`). A symbol with no enclosing module has no key.
- **Arrows.** `->` is accepted for a move and for `returns:`. For a changed member or parameter type it is accepted only on a modified (`*`) line, because `cb: (x) -> void` on any other line is a type, not a change. A move or `returns:` with no arrow has no old side.
- **A function matches the filter on its return types as well as its text and comment** (they are part of the folded signature); parameter changes and calls are entries and match on their own.
- **Comments** split at the first ` — ` or ` -- `, whichever comes first.
- **Unclosed fences** count as blocks everywhere (viewer, key set), matching how the editor draws them.
- **Written tasks.** `br` has no field for refs, so `BeadWriter` writes them into the task's `agent_context` JSON at `flight_deck.architecture` = `{"v":1,"refs":[...]}` (`ArchReferences`), merged beside the execution block and kept by its later writes. (The maintainer, 2026-11-12, replacing an earlier "Architecture references" description section: the description is text people read.) The inspector reads `TaskSet.Node.archRefs` from the change set.
- **`ArchBlock`** reports ranges in UTF-16 units (the styler's `NSRange`s): the whole fence, and its body lines.
- **Phone capability flag** (spec §4) is slice B's: nothing here adds it to the intake detail.

## Errata: viewer (slice B)

- **Phone flag and chips.** `WireIntakeDetail.arch` gates the viewer (set `true` by this Mac, no fetch, so independent of `visuals`). The phone has no task data, so `WireIntakePlan.archTasks` (entry key to shown task ids, optional) was added for its chips.
- **Inspector chips.** The inspector's "Whole plan" view shows task chips (the mockup does too); "This task" does not.
- **Unclosed `fd-arch` fence** on the Mac shows as code until closed (as `fd-visual`), so typing the opening fence never hides the rest of the plan.
- **Keys include the package**, so chips and refs use `<package>/<module path>[#symbol]` (slice A's ruling).
- **Empty states.** A task whose cited entries are not in the plan says so ("None of the entries this task cites are in the plan."); the inspector says "This task cites no entries." when it cites none.
- **Keyboard.** ⌥⌘→ and ⌥⌘← work while the viewer has focus (it takes focus on click).
- **Phone layout.** Counts and task chips sit under a row's name rather than beside it.
