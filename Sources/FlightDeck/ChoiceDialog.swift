// Sources/FlightDeck/ChoiceDialog.swift
import Foundation

/// The interlock in front of an irreversible keypress: **does the row I am about to press
/// really say what I think it says?**
///
/// **This is deliberately not a reader, and the distinction is the whole design.** Everything
/// the answer path needs to *know* it already has from structured data. An `AskUserQuestion`'s
/// options come from the tool call's own input — `PromptQuestion`, off the transcript the Mac
/// already tails — and a permission dialog needs no text at all, because the phone offers only
/// Allow and Deny: Deny is one Escape, and Allow is the first row. Arrows are relative, so the
/// one fact that is genuinely only on the screen is **where the cursor currently is**.
///
/// So in principle every answer is reachable blind: count from the focused row, press Return.
/// What stops that being good enough is visible in the captures. `question-single` has three
/// options in its transcript and **five** rows on screen:
///
/// ```text
/// ❯ 1. Rust
///   2. Go
///   3. Swift
///   4. Type something.        ← in no transcript
///   5. Chat about this        ← in no transcript, and below a full-width rule
/// ```
///
/// claude appends those at display time. Today they land *after* the real options, so
/// "transcript index N" and "screen row N" happen to agree — and **nothing guarantees that**.
/// A row prepended in some future build, or those two moving, would make blind counting select
/// the wrong option silently; on a permission dialog that is a decision nobody made, taken
/// from a pocket. Hence `row(_:reads:inViewport:)`: the caller says which row it believes it
/// is on and what it believes that row says, and gets back yes or no. A no is a refusal, never
/// a cue to fall back to counting.
///
/// ## What a real screen looks like
///
/// Every rule here comes from captures — the claude screens in
/// `Tests/FlightDeckTests/Fixtures/Claude/`, recorded in three batches (twelve at 2.1.241, four
/// at 2.1.247, and the four 2.1.251 checkbox screens the action-row rule below rests on), and
/// the five codex-cli 0.148.0 screens in `Fixtures/Codex/` — not from either binary's string
/// table. **Every structural rule below held unmodified against codex's screens; only the
/// marker glyph differed**, which is why it is now a parameter and why nothing else here is
/// per-agent:
///
/// - The marker is `❯`, but **its column varies by dialog kind** — column 2 for a permission
///   and for folder-trust, column 1 for an `AskUserQuestion`. claude positions with absolute
///   column moves (`ESC[2G❯ESC[4G1.ESC[7GYes`), so nothing may be pinned to an indent.
/// - **Every option is numbered, in both kinds.** A rule that compared a whole row against a
///   label would see `1. Rust` where it wants `Rust` and confirm nothing, ever.
/// - **Labels wrap; they never elide.** At 60 columns a long option runs onto continuation
///   lines indented to the label column — no `…` appears in any capture — so a row reads as
///   its own text *and* as that text joined with the lines under it.
///
/// **And the trap.** claude echoes the user's own prompt as `❯ Run this exact bash command …`
/// — a marker at column 1 with **no number after it** — so every real screen carries two `❯`.
/// Keying on the marker alone finds the echo and reports the wrong row. A row here is the
/// marker **and** a number **and** a consecutively numbered neighbour; an unnumbered line is
/// not a row and cannot join a list.
///
/// **The one exception, and claude leaves it unnumbered on purpose.** A multiSelect question
/// submits through a row that reads `Submit` alone and `Next` inside a set:
///
/// ```text
///   5. [ ] Type something        ← column 2, numbered
///      Submit                    ← column 5, UNNUMBERED
/// ─────────────────────────
///   6. Chat about this           ← the screen's own numbering SKIPS the action row
/// ```
///
/// Swallowed as a continuation it disappears into row 5, and a drive ticks every box and then
/// stands in front of the one press that commits them, forever — the failure that came back
/// from a phone. So an unnumbered line joins a run when every row already in it carries a
/// checkbox, its text starts at or past those rows' text column, and it is the very next line
/// after the last of them. `actionRow` carries the reasoning for each; the short version is
/// that on a checkbox screen the option descriptions sit at column 2 and this row at column 5,
/// while on a *single-select* screen the descriptions sit at column 5 themselves — so without
/// the checkbox condition `question-single` would grow a phantom row out of its own prose.
///
/// **One reader, and it is fenced.** `menu(inViewport:marker:)` DOES read — rows and the line above
/// them — for the claude TUI menus that have no transcript to know them from (`/login`). It is the
/// same `list` reading with three extra refusals, and it exists because for those dialogs the
/// screen is the only source there is; everything above still holds for every dialog that has a
/// transcript.
///
/// The distrust `InputBar` documents applies throughout. `ghostty_surface_read_text` returns
/// plain text with no cell attributes, so nothing here can tell a dialog from a paragraph that
/// happens to contain the same words — which is why every uncertain answer is `nil` or `false`
/// rather than a best guess.
enum ChoiceDialog {
    /// U+276F, the marker **claude** draws on the focused row.
    ///
    /// The same glyph `InputBar` keys on — which is precisely why that type must never be
    /// pointed at a dialog: it would read the selected option as a draft and Ctrl-U it. And
    /// why the marker alone is not enough here; see the trap above.
    static let claudeMarker: Character = "❯"

    /// U+203A, the marker **codex** draws on the focused row — a *different character*, and
    /// the whole reason `marker` is a parameter below rather than a constant.
    ///
    /// Three glyphs are in play on one machine and conflating any two of them is the hazard:
    /// claude's `❯` (U+276F), codex's `›` (U+203A), and a shell prompt's `>` (U+003E), which
    /// is what this machine's fish draws. Established by codepoint dump of the captured lines
    /// in `Fixtures/Codex/tui.captured.provenance.json`, not by eye — on screen they are
    /// indistinguishable. Note what follows for `InputBar`, which tests `first == ❯`: it
    /// matches *nothing at all* on a codex screen, so it never could have mistaken codex's
    /// composer for a draft. The near-miss `SessionStore.rename` records is about a SHELL
    /// theme drawing `❯`, and is unchanged by anything here.
    static let codexMarker: Character = "›"

    /// Which row of the select list on screen the cursor is on, or nil when no list can be
    /// read, none is marked, or two are.
    ///
    /// The one fact that exists nowhere but the screen. Arrows are relative, so this is what
    /// turns a target row into a number of key presses — and it is all `.allow` needs, since
    /// the approval row carries no label the Mac can check against.
    ///
    /// **`marker` has no default, deliberately.** Widening the parser to a second agent is
    /// the moment a defaulted `❯` stops being a convenience and becomes claude's grammar
    /// silently applied to somebody else's screen. Every caller is a driver stating its own
    /// agent's glyph; there is no generic answer to fall back to.
    static func focusedRow(inViewport viewport: String, marker: Character) -> Int? {
        guard let list = list(inViewport: viewport, marker: marker) else { return nil }
        let marked = list.indices.filter { list[$0].isMarked }
        // A list with no cursor, or with two, is not a dialog anyone is being offered.
        guard marked.count == 1 else { return nil }
        return marked.first
    }

    /// Whether row `index` of the select list on screen reads exactly as `label`.
    ///
    /// **The interlock.** False means refuse — the screen is not the one the caller thinks it
    /// is looking at — and never means "count instead". `index` out of range is false rather
    /// than a trap, because the list on screen is shorter than the caller expected exactly when
    /// something has gone wrong.
    static func row(
        _ index: Int, reads label: String, inViewport viewport: String, marker: Character
    ) -> Bool {
        guard let list = list(inViewport: viewport, marker: marker),
              list.indices.contains(index)
        else { return false }
        return list[index].reads(normalized(label))
    }

    /// Whether the **last** `marker` line on screen is itself a numbered row. The shape that
    /// tells a dialog apart from a composer, for `AgentTextChannel.isKnownNonComposer`.
    ///
    /// The discriminator is marker **plus a number**, never the marker alone, because both
    /// agents draw their marker on an ordinary composer too: claude echoes the user's own
    /// prompt as `❯ Run this exact bash command …`, and codex's idle placeholder hint is
    /// literally `› Ask Codex to do anything`. Both are prose after the marker; a dialog puts
    /// ` N. ` there. Keying on the marker alone would veto every idle tab of both agents and
    /// stop injection entirely.
    ///
    /// **Only the marker's own line is read, and the line under it deliberately is not.** Every
    /// dialog capture in `Fixtures/Claude` and `Fixtures/Codex` that this rule catches is
    /// caught on the marker line itself; not one is caught by the line below, so widening to a
    /// second row would buy nothing measured — and it would cost something real. A multi-row
    /// composer draft puts its *second* row directly under the marker, so a person writing
    /// `❯ Here are my picks` / `  1. foo` would have their own draft read as a dialog and their
    /// message silently refused.
    ///
    /// **The residual cost of the rule, stated rather than hidden:** a single-row draft that
    /// begins `1. ` is indistinguishable from a focused option and will be vetoed. That is a
    /// refused injection, which the caller logs, versus typing into a live permission prompt —
    /// and `question-two-review` (claude) and `workspace-trust` (codex) carry no footer token
    /// at all, so nothing else catches them.
    ///
    /// **Deliberately looser than `list(inViewport:marker:)`, and it must stay that way.**
    /// That parser requires a run of at least two contiguously numbered rows because it is an
    /// interlock in front of an irreversible keypress, where "I am not certain" must mean
    /// refuse. This is the opposite duty: it decides whether Flight Deck may *type into* the
    /// screen, so the cost of being too strict is an injection landing inside a dialog. A
    /// future single-row prompt, or one whose second row scrolls off a short viewport, would
    /// be a list of one — invisible to `list`, and still a dialog. Tightening this into
    /// agreement with `list` would silently make that dialog typeable.
    ///
    /// `parse` is nevertheless shared with `list`, since what counts as a numbered *row* — the
    /// marker-then-space, the `N.`, the optional checkbox, the non-empty label — is the same
    /// grammar in both duties, and a second copy of it would drift.
    static func hasNumberedRowAtMarker(inViewport viewport: String, marker: Character) -> Bool {
        let lines = viewport.components(separatedBy: "\n")
        // The two steps disagree slightly about what leading whitespace is: this trims all of
        // Unicode's, `parse` drops only spaces. A line indented with a tab or an NBSP would
        // therefore be found here and rejected there — no veto. That is the fail-open
        // direction and no capture exhibits it, since a terminal pads with spaces.
        guard let markerLine = lines.last(where: {
            $0.trimmingCharacters(in: .whitespaces).first == marker
        }) else { return false }
        return parse(markerLine, marker: marker) != nil
    }

    /// Whether the select list on screen is an `AskUserQuestion`, or the review page that ends a
    /// set of them, rather than a permission dialog.
    ///
    /// Told by rows claude draws itself: `Chat about this` closes every question, whatever its
    /// options, and `Submit answers` opens the review page. Read from the last marker line down,
    /// so a question left in the scrollback above a permission dialog is not mistaken for it, and
    /// as a whole row, so an option or a command that contains the words is not either.
    static func showsQuestion(inViewport viewport: String, marker: Character) -> Bool {
        let lines = viewport.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let cursor = lines.lastIndex(where: { $0.first == marker }) else { return false }
        return lines[cursor...].contains { line in
            var row = Substring(line)
            if row.first == marker { row = row.dropFirst().drop { $0 == " " } }
            let number = row.prefix { $0.isASCII && $0.isNumber }
            if !number.isEmpty, row.dropFirst(number.count).hasPrefix(". ") {
                row = row.dropFirst(number.count + 2)
            }
            return row == "Chat about this" || row == "Submit answers"
        }
    }

    // MARK: - Reading the screen

    /// One row of a select list.
    private struct Row {
        /// The number the screen draws beside the row, or nil for the action row — which the
        /// screen does not number at all. It numbers `Type something` **5** and `Chat about
        /// this` **6**, straight past the row between them, so any number invented here would
        /// be one the screen contradicts, and `list`'s contiguity check reads this field.
        var number: Int?
        var isMarked: Bool
        /// The row's own text, with the marker, the `N.` and any preview beside it removed.
        var label: String
        /// Where the text after the `N.` begins, as a column in the original line — `5` for
        /// both `  1. [ ] Trail mix` and `  1. Rust`, since it is measured before the box is
        /// taken. The action row is admitted by that column and never by an indent, for the
        /// reason the marker is not pinned to one: claude positions with absolute column moves.
        var textColumn: Int
        /// Whether the row drew a checkbox, i.e. whether this is a multi-select question.
        var isCheckbox: Bool = false
        /// The viewport line the row was read from. Set by `list` and used by `menu`, which
        /// needs to know what sits above and below the list; nothing that decides a keypress
        /// reads it.
        var line = 0
        /// Unnumbered lines under it: a wrapped label at a narrow width, or an
        /// `AskUserQuestion` option's description. **The screen does not distinguish them** —
        /// both sit at the label's column.
        var continuations: [String] = []

        /// Whether this row reads as `expected`: as its own text, or as its text joined with a
        /// run of the lines under it. A wrapped label reassembles that way; a description
        /// simply never matches, because it is never *joined to* the label it follows.
        func reads(_ expected: String) -> Bool {
            if label == expected { return true }
            var joined = label
            for continuation in continuations {
                joined += " " + continuation
                if joined == expected { return true }
            }
            return false
        }
    }

    /// A select-list row: optional marker, then `N.`, then the label.
    ///
    /// **The number is not optional, and that is the point.** See the trap in this type's
    /// documentation: an unnumbered line carrying the marker is claude echoing what the user
    /// typed, and reading it as an option reports a row nobody is on.
    ///
    /// **A multi-select row carries a checkbox — `❯ 1. [ ] Trail mix` — and it IS stripped
    /// now.** It deliberately was not, back when this feature refused to answer a multi-select:
    /// a screen nothing could drive was a screen the interlock should decline to confirm. The
    /// driver ticks boxes today, and leaving the glyph in made `row(k, reads: "Trail mix")`
    /// false for every checkbox row — so a drive aborted at the first one, part-way through a
    /// form, which is precisely the failure that sent this back from the phone.
    ///
    /// Only the box is taken, never a bracketed word that happens to start a label: the
    /// pattern is a bracket, one space-or-tick, a bracket, a space, and it must sit
    /// immediately after the `N.` — and nothing looser, because `isCheckbox` is `actionRow`'s
    /// first conjunct. A `[x]` or a `[1]` admitted as a box is a screen that grows an
    /// unnumbered row out of whatever sits under its options. A box shape no capture draws
    /// leaves the row unchecked, the action row unadmitted and the drive refused, which is the
    /// direction this file fails in.
    ///
    /// **An option's `preview` is cut off the end** — see `beforePreview`.
    private static func parse(_ line: String, marker: Character) -> Row? {
        var rest = Substring(line).drop(while: { $0 == " " })
        var isMarked = false
        if rest.first == marker {
            isMarked = true
            rest = rest.dropFirst()
            guard rest.first == " " else { return nil }
            rest = rest.drop(while: { $0 == " " })
        }

        let digits = rest.prefix(while: { $0.isNumber })
        guard let number = Int(digits) else { return nil }
        rest = rest.dropFirst(digits.count)
        guard rest.first == "." else { return nil }
        rest = rest.dropFirst()
        guard rest.first == " " else { return nil }

        rest = rest.drop(while: { $0 == " " })
        let textColumn = line.distance(from: line.startIndex, to: rest.startIndex)

        // The checkbox, if this is a multi-select row. `[ ]` unticked, `[✔]` ticked, each
        // followed by a space — all five checkbox captures draw exactly those two shapes and
        // nothing else is admitted. Dropped so the row reads as the option's own words, which
        // is what the transcript holds and therefore what the interlock compares against.
        var isCheckbox = false
        let box = Array(rest.prefix(4))
        if box.count == 4, box[0] == "[", box[1] == " " || box[1] == "✔", box[2] == "]",
           box[3] == " " {
            isCheckbox = true
            rest = rest.dropFirst(4).drop(while: { $0 == " " })
        }

        let label = normalized(beforePreview(rest))
        guard !label.isEmpty else { return nil }
        return Row(number: number, isMarked: isMarked, label: label, textColumn: textColumn,
                   isCheckbox: isCheckbox)
    }

    /// The select list on screen, or nil when there is none.
    ///
    /// The **last** one wins: a dialog can appear both live and as a scrollback echo of an
    /// earlier one above it. Same rule, and the same reason, as `InputBar.read` locking onto
    /// the last input box.
    ///
    /// A list is a run of **at least two** rows numbered `1.`, `2.`, `3.` … with no gap, and —
    /// on a multiSelect screen — the unnumbered action row `actionRow` admits at the end. That
    /// contiguity is the second half of the defence against the echoed-prompt trap, and it is
    /// what keeps a numbered paragraph from being confirmed: one row is a citation or a diff
    /// hunk, not a choice. A blank line, a rule, or any other unindented text ends the run —
    /// which is what splits an `AskUserQuestion`'s options from the `5. Chat about this` claude
    /// draws below the closing rule.
    ///
    /// **The action row is admitted one line late, and that deferral is load-bearing.** A
    /// wrapped label satisfies every one of `actionRow`'s conditions — at the moment it is read
    /// the row it wraps IS the run's last row and has no continuations yet — so a candidate is
    /// held back until the next line says which it was. A line continuing the numbering demotes
    /// it to a continuation, and so does a further indented line — two indented lines under a
    /// row mean the first of them was a wrap, not the row a list ends on. Anything else confirms
    /// it — a blank line, a rule, unindented text, a row that breaks the numbering, or the end
    /// of the viewport — because **nothing follows the action row inside a list**. That is the
    /// invariant, and what protects it on a real screen is the full-width rule claude draws
    /// under the action row: `Chat about this` is numbered **6** where the last option is **5**,
    /// so it would otherwise *look* like it continues the run and demote a genuine `Submit`.
    /// Every capture draws that rule; a build that stopped would take the action row back out
    /// of reach, which is a refusal, not a wrong keypress.
    private static func list(inViewport viewport: String, marker: Character) -> [Row]? {
        var lists: [[Row]] = []
        var current: [Row] = []
        // A line with the action row's shape, held until the next line says which it was.
        var pending: Row?

        // It was a wrapped label or a description after all: file it under the row above it,
        // which is where `continuation` would have put it had it been tried first.
        func demoteCandidate() {
            guard let candidate = pending else { return }
            current[current.count - 1].continuations.append(candidate.label)
            pending = nil
        }
        // Nothing followed that could have continued the run, so it really is the action row —
        // and it is the last row of its list.
        func confirmCandidate() {
            guard let candidate = pending else { return }
            current.append(candidate)
            pending = nil
        }

        for (lineNumber, line) in viewport.components(separatedBy: "\n").enumerated() {
            if var row = parse(line, marker: marker) {
                row.line = lineNumber
                // Counted without the candidate, which is exactly what is in question here.
                if row.number == current.count + 1 {
                    demoteCandidate()
                    current.append(row)
                    continue
                }
                // The numbering broke. Close what is open; this row may still head a new list.
                confirmCandidate()
                lists.append(current)
                current = row.number == 1 ? [row] : []
            } else if pending == nil, !current.isEmpty,
                      let candidate = actionRow(line, after: current, marker: marker) {
                pending = candidate
            } else if !current.isEmpty, let continuation = continuation(line, marker: marker) {
                demoteCandidate()
                // Empty is a line of nothing but preview box: it belongs to the row, so it must
                // not end the run, and it has no words to join to the label.
                if !continuation.isEmpty {
                    current[current.count - 1].continuations.append(continuation)
                }
            } else {
                confirmCandidate()
                lists.append(current)
                current = []
            }
        }
        // The viewport ended on the candidate: nothing follows it, which is the action row's
        // own defining property.
        confirmCandidate()
        lists.append(current)
        return lists.last(where: { $0.count >= 2 })
    }

    // MARK: - Reading a menu nobody told us about

    /// A select list read off the screen **with no transcript behind it** — claude's own TUI
    /// menus (`/login`'s "Select login method:", `/model`, a resume picker), which never reach
    /// the transcript and so have nothing but this to name them.
    ///
    /// **This widens nothing.** It is `list` and `focusedRow`'s own reading, with the rows and
    /// the line above them handed back, plus three refusals that exist because there is no
    /// transcript to cross-check the result against:
    ///
    /// - **A checkbox list is not a menu.** A multiSelect screen has an action row and an order
    ///   of operations (`AnswerPlan`); a menu is one pick, then Return.
    /// - **The cursor must be unambiguous** — exactly one marked row, as `focusedRow` requires.
    /// - **The last marker on screen must be the list's own focused row.** The idle composer
    ///   draws `❯` too, and so does claude's echo of the user's prompt; a list with a marker
    ///   line BELOW it is scrollback over a live composer, not the thing the session is blocked
    ///   on. This is the one check with no `list` counterpart, and it is what keeps a numbered
    ///   list in an old answer, above a prompt, from becoming a card.
    ///
    /// **An unnumbered menu produces nothing, and that is the rule rather than a gap.** The
    /// first-run theme picker draws `❯ ✔ Dark mode` with no numbers
    /// (`Fixtures/Claude/login-theme-picker.captured.txt`): there is no run of numbered rows for
    /// `list` to find, so there is no card, and the session reads "Waiting for you". A card for
    /// a list nothing here can count is a card that presses a wrong row.
    ///
    /// The known limitation `list` documents — numbered lines in claude's own prose being the
    /// last run on screen — applies unchanged and fails the same way: toward no card, or toward
    /// a card whose answer the interlock then refuses (`row(_:reads:)` against the same screen).
    struct Menu: Equatable {
        struct Row: Equatable {
            var label: String
            /// The unnumbered lines under the row, joined. A wrapped label and an option's
            /// description look the same on screen, so this is whichever it is.
            var detail: String?
        }
        /// The nearest non-blank line above the first row — "Select login method:" — or nil
        /// when there is none within two blank lines, or it is a rule.
        var prompt: String?
        var rows: [Row]
        var focused: Int
    }

    static func menu(inViewport viewport: String, marker: Character) -> Menu? {
        guard let list = list(inViewport: viewport, marker: marker),
              list.allSatisfy({ $0.number != nil && !$0.isCheckbox }),
              let focused = focusedRow(inViewport: viewport, marker: marker),
              let first = list.first
        else { return nil }

        let lines = viewport.components(separatedBy: "\n")
        guard let lastMarker = lines.lastIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).first == marker
        }), lastMarker == list[focused].line else { return nil }

        return Menu(
            prompt: promptLine(above: first.line, in: lines),
            rows: list.map {
                Menu.Row(label: $0.label,
                         detail: $0.continuations.isEmpty
                             ? nil : $0.continuations.joined(separator: " "))
            },
            focused: focused
        )
    }

    /// The line a menu is asking its question on: the nearest non-blank one above the list,
    /// skipping at most two blank lines, and only when it holds a letter — a full-width rule
    /// is the edge of a box, not a question.
    private static func promptLine(above line: Int, in lines: [String]) -> String? {
        var index = line - 1
        var blanks = 0
        while index >= 0, normalized(lines[index]).isEmpty {
            blanks += 1
            index -= 1
            if blanks > 2 { return nil }
        }
        guard index >= 0 else { return nil }
        let text = normalized(lines[index])
        guard text.contains(where: \.isLetter) else { return nil }
        return text.count <= 200 ? text : String(text.prefix(200))
    }

    /// The unnumbered row a multiSelect question submits through, or nil for any other line.
    ///
    /// **This proposes; `list` disposes.** A wrapped label satisfies every condition below, so
    /// a non-nil answer is a candidate held for one line rather than a row — see `list`.
    ///
    /// The exception to "an unnumbered line is not a row", fenced by four conditions. Each was
    /// measured against the captures and each holds something the others do not:
    ///
    /// 0. **The run already holds at least two rows.** Every multiSelect draws its options and
    ///    then `Type something` before this row, so the condition costs nothing on a real
    ///    screen — and without it one `1. [ ] …` line plus one wrapped line under it is a
    ///    two-row "list". claude writes ordinary markdown checklists in its own output, and
    ///    since the LAST qualifying run wins, such a checklist would outrank the live
    ///    permission dialog above it: `focusedRow` goes to nil and Allow-from-phone stops
    ///    working for as long as the checklist is on screen.
    /// 1. **Every row already in the run carries a checkbox.** Only a multiSelect screen has an
    ///    action row. Without this, `question-single.captured.txt`'s descriptions — which sit at
    ///    **column 5**, the very column a checkbox screen's action row sits at — would each
    ///    become one, closing the run at the first description and moving every index under the
    ///    driver. It is also what keeps the rule away from codex: no capture in `Fixtures/Codex/`
    ///    draws a checkbox, so it can never fire there.
    /// 2. **The text starts at or past the run's own text column.** On a checkbox screen the
    ///    option descriptions sit at **column 2** and the action row at **column 5**; this is
    ///    what tells those two apart on one screen.
    /// 3. **It is the very next line after the last row**, which is what `continuations` being
    ///    empty says — no other line can have intervened, because a line that is neither a row
    ///    nor a continuation closes the run. This is what keeps the echoed prompt out: `❯ Use
    ///    the AskUserQuestion tool …` is a marker with no number too, but it sits above the
    ///    dialog and never one line under a row.
    ///
    /// **No label is matched here, deliberately** — `Submit` and `Next` are claude's words, not
    /// this file's.
    ///
    /// **And nothing else checks them any more either.** That sentence used to end "…
    /// `row(_:reads:)`'s caller checks them against `AnswerPlan.actionLabel`, so a build that
    /// renders something else in this position is refused and the drive aborts". The caller it
    /// named was `SessionStore.rowLabel`, deleted when the planned answer drive stopped reading
    /// rows: `row(_:reads:)`'s only production callers are now on the single-select `.option`
    /// path, which refuses a `multiSelect` question before it gets here. So a build that renders
    /// something else in this position is PRESSED ON, not refused — and nothing bounds that.
    /// **Not the shape of a checkbox screen, in particular**, which an earlier version of this
    /// paragraph offered: the row this rule admits is the one row of a checkbox screen that does
    /// NOT toggle. It reads `Next` or `Submit` and advances the question, so a press that misses
    /// it lands on a checkbox or on the unnumbered rows below, and the plan's final `.submit`
    /// step presses again regardless. `SessionStore.drive(_:driver:injector:id:token:)` carries
    /// the full account.
    private static func actionRow(_ line: String, after run: [Row], marker: Character) -> Row? {
        guard run.count >= 2, let last = run.last, run.allSatisfy(\.isCheckbox),
              last.continuations.isEmpty
        else { return nil }

        var rest = Substring(line).drop(while: { $0 == " " })
        var isMarked = false
        if rest.first == marker {
            isMarked = true
            rest = rest.dropFirst().drop(while: { $0 == " " })
        }

        let textColumn = line.distance(from: line.startIndex, to: rest.startIndex)
        guard textColumn >= last.textColumn else { return nil }
        let label = normalized(rest)
        guard !label.isEmpty else { return nil }
        return Row(number: nil, isMarked: isMarked, label: label, textColumn: textColumn)
    }

    /// A line belonging to the row above it: indented, non-empty, and not a row itself.
    ///
    /// Indentation is what excludes the footer (`Enter to select · ↑/↓ to navigate …`) and the
    /// full-width `─` rules, which claude draws from column 1.
    ///
    /// Returns its text with any preview cut away, so a line that is ALL preview — the box
    /// continuing down beside or below the options — comes back empty rather than nil.
    private static func continuation(_ line: String, marker: Character) -> String? {
        guard line.first == " ", parse(line, marker: marker) == nil,
              !normalized(line).isEmpty
        else { return nil }
        return normalized(beforePreview(Substring(line)))
    }

    /// `text` up to where an `AskUserQuestion` option's **preview** begins, or all of it.
    ///
    /// Claude draws an option's `preview` as a box to the RIGHT of the options, on the same
    /// terminal lines: `❯ 1. Band word (Recommended)      ┌────…┐` (`question-preview`).
    /// Read to the end of the line, that row's label is the words plus the box, it confirms
    /// against nothing the transcript holds, and every answer to a preview question is refused
    /// before a key moves — the failure that came back from the phone.
    ///
    /// The preview's column is marked by **two or more blanks and then a box-drawing glyph**
    /// (U+2500–U+257F). Both halves are needed. A label may contain a box glyph after a single
    /// space (`Split │ pane`), and a label may be followed by blanks with nothing after them;
    /// neither is cut. A label that itself contained two spaces and a box glyph would be cut
    /// short and then fail to match the transcript, which is a refusal, not a wrong press.
    private static func beforePreview(_ text: Substring) -> Substring {
        var blanks = 0
        for index in text.indices {
            let character = text[index]
            if character.isWhitespace {
                blanks += 1
                continue
            }
            if blanks >= 2, let scalar = character.unicodeScalars.first,
               (0x2500...0x257F).contains(scalar.value) {
                return text[..<index]
            }
            blanks = 0
        }
        return text
    }

    /// What two strings are compared as: whitespace runs collapsed, ends trimmed.
    ///
    /// A terminal lays a label out on a fixed grid, so the space between two words on screen
    /// may be one cell or three, and the separator claude draws after the marker is U+00A0
    /// rather than a space — which `Character.isWhitespace` covers and a trim of plain spaces
    /// would not.
    private static func normalized<S: StringProtocol>(_ text: S) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
