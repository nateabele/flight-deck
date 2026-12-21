import FleetKit
import Foundation

/// Names the dialog a claude session is blocked on **from the terminal screen alone**, for the
/// dialogs claude never writes to its transcript — see `ScreenPromptID` for why those exist and
/// how a phone is told.
///
/// Pure over a viewport string, so every rule here is testable against a capture
/// (`Fixtures/Claude/login-*.captured.txt`). These shapes are tried in this order, most specific
/// first (the folder-trust screen, between the sign-in and the menu, is documented at
/// `workspaceTrust`):
///
/// - **A sign-in** — the browser-did-not-open screen of claude's OAuth login.
/// - **A menu** — a numbered select list (`ChoiceDialog.menu`).
/// - **A panel** — an unnumbered select list in a full-width rule box with an `enter to
///   select` hint (2.1.346's `/chrome`). Tried after the menu, and it refuses numbered rows, so
///   no screen the menu reads changes.
///
/// Anything else is `nil`, which is "Waiting for you", unchanged from before this existed.
/// **Both fail toward nothing**: a screen this cannot read produces no card, never a guess.
enum ScreenPromptReader {
    /// The line claude draws under the URL, asking for the code the redirect page displays.
    /// Matched as a substring of the trimmed line rather than exactly: the glyph after it
    /// (`>`) is the prompt cursor and the text before it has been indented by every capture.
    static let pasteCodeMarker = "Paste code here if prompted"

    /// What a menu with no line above it asks. A card needs *a* question; this is honest about
    /// not knowing what it is rather than inventing one.
    static let unnamedMenuQuestion = "Claude is waiting for you to choose"

    static func read(inViewport viewport: String) -> OpenPrompt? {
        signIn(inViewport: viewport) ?? workspaceTrust(inViewport: viewport)?.prompt
            ?? menu(inViewport: viewport) ?? panel(inViewport: viewport)?.prompt
    }

    /// Whether claude shows a question of its own before it has started: the text style, the security notes,
    /// the sign-in, the API key. Asked only of a tab with no status yet, so it can be a guess by a few
    /// words: a wrong yes points a person at their terminal for a moment. A wrong no was worse: the stage said
    /// "Claude is working. Nothing for you to do right now." while the text style waited for good
    /// (2.1.348 gives its rows no numbers, so nothing else here reads it).
    static func showsSetup(inViewport viewport: String) -> Bool {
        if read(inViewport: viewport) != nil { return true }
        let screen = viewport.lowercased()
        return ["choose the text style", "enter to continue", "enter to confirm", "enter to retry"].contains(where: screen.contains)
    }

    // MARK: Folder trust

    /// The header claude draws above the folder it is asking about.
    static let accessingWorkspaceMarker = "Accessing workspace:"
    /// The trust screen's accepting row, exactly as claude labels it.
    static let trustFolderLabel = "Yes, I trust this folder"
    /// The same row in a linked worktree (2.1.347), where a yes trusts the repository's main checkout
    /// and with it all of its worktrees.
    static let trustRepositoryLabel = "Yes, I trust this folder and its repository"
    static let trustDeclineLabel = "No, exit"
    /// The rows a trust screen can have: the decline and one of the two others. Matched by these
    /// exact words because the screen gives nothing else to go on: since 2.1.310 they carry no numbers.
    static let trustRowLabels: Set<String> = [trustFolderLabel, trustRepositoryLabel, trustDeclineLabel]
    /// The line above the repository that a yes trusts.
    static let repositoryMarker = "This folder is part of the repository at:"
    /// The text right under the repository, with no blank line between them.
    static let repositoryTextPrefix = "Saying yes"

    /// claude's folder-trust screen, read.
    struct WorkspaceTrust {
        /// What a yes trusts.
        enum Scope: Equatable {
            case folder
            /// The whole repository the folder is in. nil when the screen says so but its path cannot be read.
            case repository(String?)
        }
        /// The folder claude is asking about.
        var folder: String
        /// The rows' labels, top to bottom, as the screen orders them.
        var rows: [String]
        /// Which of `rows` the cursor is on.
        var focused: Int
        var prompt: OpenPrompt
        /// Which of `rows` says yes.
        var acceptRow = 0
        var scope = Scope.folder
        /// The key each of `rows` prints, when the agent answers by pressing it rather than by
        /// moving a cursor (grok: `y` / `n`). nil for claude, whose rows carry none and whose
        /// answer is arrows and Return.
        var keys: [Character]? = nil
        /// Which of `rows` declines, for a screen answered by key: a deny presses that row's
        /// key. nil with `keys`.
        var declineRow: Int? = nil
    }

    /// claude's folder-trust screen: its rows, its cursor, and the folder it asks about.
    ///
    /// **Shown before claude has booted far enough to write a status file or fire a hook**, so
    /// a tab on it has no activity at all and the generic `menu` reading is never asked — see
    /// `SessionStore.trustScreen(for:)`.
    ///
    /// **Its own reader, not `ChoiceDialog.menu`, because claude changed the screen under it.**
    /// 2.1.241 drew `❯ 1. Yes, I trust this folder` / `2. No, exit`; 2.1.310 draws the rows
    /// unnumbered and the other way up — `❯ No, exit` first and focused, `Yes, I trust this
    /// folder` under it (`workspace-trust-310.captured.txt`). `ChoiceDialog` refuses an
    /// unnumbered list by design, so it reads nothing on a current claude. This reader accepts
    /// either, and makes up for having no numbers by asking more of everything else:
    ///
    /// - the `Accessing workspace:` header, with the rows below it;
    /// - exactly two rows on adjacent lines: the decline, and a yes this knows;
    /// - exactly one of them carrying the cursor;
    /// - no `❯` line below them — a composer under the rows would make them scrollback.
    ///
    /// The folder is every non-blank line under the header up to the first blank one, joined
    /// without spaces: a long path wraps at the terminal's width, with no space at the break. The
    /// repository's path wraps too, with a bar in front of each piece
    /// (`workspace-trust-worktree-347-narrow.captured.txt`).
    static func workspaceTrust(inViewport viewport: String) -> WorkspaceTrust? {
        let lines = viewport.components(separatedBy: "\n")
        guard let header = lines.lastIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == accessingWorkspaceMarker
        }) else { return nil }

        guard let (folder, next) = path(under: header, in: lines) else { return nil }

        var rows: [(label: String, marked: Bool, line: Int)] = []
        for index in next..<lines.count {
            if let row = trustRow(lines[index]) { rows.append((row.label, row.marked, index)) }
        }
        guard rows.count == 2, rows.filter({ $0.label == trustDeclineLabel }).count == 1,
              let accept = rows.firstIndex(where: { $0.label != trustDeclineLabel }),
              rows[1].line == rows[0].line + 1,
              rows.filter(\.marked).count == 1,
              let focused = rows.firstIndex(where: \.marked),
              !lines[(rows[1].line + 1)...].contains(where: {
                  $0.trimmingCharacters(in: .whitespaces).first == ChoiceDialog.claudeMarker
              })
        else { return nil }

        let labels = rows.map(\.label)
        let marker = lines[next..<rows[0].line].firstIndex { $0.trimmingCharacters(in: .whitespaces) == repositoryMarker }
        let scope: WorkspaceTrust.Scope = marker == nil && labels[accept] == trustFolderLabel
            ? .folder : .repository(marker.flatMap { repositoryPath(under: $0, in: lines) })
        // What a phone shows must say what a yes trusts.
        var text = "Trust \(folder)? Claude will be able to read, edit, and execute files here."
        if case .repository(let repository) = scope {
            text = "Trust \(folder) and its whole repository\(repository.map { " " + $0 } ?? "")? "
                + "Claude will be able to read, edit, and execute files there, and its settings can run commands."
        }
        let question = PromptQuestion(
            question: text, options: labels.map { PromptQuestion.Option(label: $0) }
        )
        return WorkspaceTrust(
            folder: folder, rows: labels, focused: focused,
            prompt: .question(callID: ScreenPromptID.menu(prompt: text, labels: labels), [question]),
            acceptRow: accept, scope: scope
        )
    }

    /// The absolute path under the line `header`, rejoined, and the first line after it.
    static func path(under header: Int, in lines: [String]) -> (path: String, next: Int)? {
        var path = ""
        var next = header + 1
        while next < lines.count, isBlank(lines[next]) { next += 1 }
        while next < lines.count, !isBlank(lines[next]) {
            path += lines[next].trimmingCharacters(in: .whitespaces)
            next += 1
        }
        return path.hasPrefix("/") ? (path, next) : nil
    }

    /// The same for the repository: text follows with no blank line, and a wrapped path has bars. A
    /// path that looks like either comes out wrong, and then it is not the project's, so no yes is carried.
    private static func repositoryPath(under header: Int, in lines: [String]) -> String? {
        let pieces = lines[(header + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }
            .prefix { !$0.hasPrefix(repositoryTextPrefix) }
            .map { $0.first == "│" ? $0.dropFirst().trimmingCharacters(in: .whitespaces) : $0 }
        return path(under: 0, in: [""] + pieces)?.path
    }

    /// One trust-screen row: an optional `❯`, an optional `N.`, then one of the known labels.
    private static func trustRow(_ line: String) -> (label: String, marked: Bool)? {
        var rest = Substring(line).drop(while: \.isWhitespace)
        let marked = rest.first == ChoiceDialog.claudeMarker
        if marked { rest = rest.dropFirst().drop(while: \.isWhitespace) }
        let digits = rest.prefix(while: \.isNumber)
        if !digits.isEmpty, rest.dropFirst(digits.count).first == "." {
            rest = rest.dropFirst(digits.count + 1).drop(while: \.isWhitespace)
        }
        let label = rest.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return trustRowLabels.contains(label) ? (label, marked) : nil
    }

    // MARK: Menu

    static func menu(inViewport viewport: String) -> OpenPrompt? {
        guard let menu = ChoiceDialog.menu(
            inViewport: viewport, marker: ChoiceDialog.claudeMarker
        ) else { return nil }
        let question = PromptQuestion(
            question: menu.prompt ?? unnamedMenuQuestion,
            options: menu.rows.map { PromptQuestion.Option(label: $0.label, detail: $0.detail) }
        )
        return .question(
            callID: ScreenPromptID.menu(prompt: menu.prompt, labels: menu.rows.map(\.label)),
            [question]
        )
    }

    // MARK: Panel

    /// The key hint a panel draws on its last line, matched as one whole ` · `-separated segment
    /// of it, lowercased. 2.1.346 draws `↑/↓ to navigate · enter to select · esc to close` on
    /// `/chrome`'s top level and `enter to select · esc to go back` on its browser picker.
    static let panelHintSegment = "enter to select"

    /// Whether `line` is a panel's key hint: `·`-separated segments, one of them exactly
    /// `panelHintSegment`. Whole segments, so prose that mentions the words does not count.
    static func isPanelHint(_ line: String) -> Bool {
        line.split(separator: "·").contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == panelHintSegment
        }
    }

    /// claude's framed panel, read: an unnumbered select list inside a full-width rule box.
    struct Panel {
        /// The panel's first line (`Claude in Chrome`).
        var title: String
        /// The rows top to bottom: the text before the first run of two or more spaces is the
        /// label, and whatever follows is the detail (`Browser 1` / `macOS`).
        var rows: [PromptQuestion.Option]
        /// Which of `rows` the cursor is on.
        var focused: Int
        var prompt: OpenPrompt
    }

    /// claude's framed panel (2.1.346's `/chrome`): a rule above and below, a title, prose and
    /// status lines, then one unnumbered select list with the cursor on a row, and the hint
    /// `enter to select · esc to go back` (`chrome-panel-346.captured.txt`).
    ///
    /// `ChoiceDialog.menu` refuses an unnumbered list by design, because without numbers an
    /// indented line of prose looks like a row. This reader makes up for having no numbers
    /// with the panel's frame. Each condition below fails toward no card:
    ///
    /// - the key hint (`isPanelHint`) is on screen, and no `❯` line is under it (a composer below the panel would
    ///   make the panel scrollback);
    /// - the first non-blank line under the hint is a rule, and there is a rule above it. The
    ///   panel is what lies between them;
    /// - exactly one `❯` line inside the panel, and its text is not numbered (a numbered list
    ///   is `menu`'s, which `read` tries first);
    /// - the rows are the lines next to the cursor's row whose text starts in the cursor row's
    ///   text column, and the run has a blank line or a less-indented line on each side.
    ///   A wrapped row or a stray line makes the run fail, not grow.
    ///
    /// The question is the nearest line above the rows when it is a heading, ending in `:`
    /// (`One browser is connected:`), with the title in the header. Otherwise the line above is
    /// a status line (`By default:  ◯ off` on the top level) and the title is the question,
    /// with no header. The id hashes both with the labels, so a
    /// status line changing (`By default: ◯ off`) does not retire the card, and the cursor moving
    /// does not either.
    static func panel(inViewport viewport: String) -> Panel? {
        let lines = viewport.components(separatedBy: "\n")
        guard let hint = lines.lastIndex(where: isPanelHint),
              !lines[(hint + 1)...].contains(where: isMarkerLine),
              let below = lines[(hint + 1)...].firstIndex(where: { !isBlank($0) }),
              isRule(lines[below]),
              let top = lines[..<hint].lastIndex(where: isRule)
        else { return nil }

        let inside = (top + 1)..<hint
        let markers = inside.filter { isMarkerLine(lines[$0]) }
        guard markers.count == 1, let cursor = markers.first,
              let column = panelRowColumn(lines[cursor])
        else { return nil }

        func rowText(_ index: Int) -> String? {
            guard inside.contains(index) else { return nil }
            let chars = Array(lines[index])
            if index == cursor { return String(chars[column...]) }
            guard chars.count > column, chars[..<column].allSatisfy(\.isWhitespace),
                  !chars[column].isWhitespace else { return nil }
            return String(chars[column...])
        }
        func closesRun(_ index: Int) -> Bool {
            guard inside.contains(index) else { return true }
            let line = lines[index]
            return isBlank(line) || line.prefix(while: \.isWhitespace).count < column
        }

        var first = cursor
        while rowText(first - 1) != nil { first -= 1 }
        var last = cursor
        while rowText(last + 1) != nil { last += 1 }
        guard closesRun(first - 1), closesRun(last + 1) else { return nil }

        var rows: [PromptQuestion.Option] = []
        for index in first...last {
            guard let text = rowText(index), let row = panelRow(text) else { return nil }
            rows.append(row)
        }

        guard let titleLine = inside.first(where: { !isBlank(lines[$0]) }), titleLine < first
        else { return nil }
        let title = collapsed(lines[titleLine])
        var question = title
        var above = first - 1
        while above > titleLine, isBlank(lines[above]) { above -= 1 }
        if above > titleLine, collapsed(lines[above]).hasSuffix(":") {
            question = collapsed(lines[above])
        }
        let header = question == title ? nil : title

        let labels = rows.map(\.label)
        let open = OpenPrompt.question(
            callID: ScreenPromptID.menu(prompt: [header, question].compactMap { $0 }.joined(separator: "\n"),
                                        labels: labels),
            [PromptQuestion(header: header, question: question, options: rows)]
        )
        return Panel(title: title, rows: rows, focused: cursor - first, prompt: open)
    }

    /// The column a panel's row text starts at, from the cursor's line: past the `❯` and the
    /// separator after it, which claude draws as U+00A0 on some screens. nil for a numbered
    /// row (`❯ 1. …`), which is `menu`'s to read.
    private static func panelRowColumn(_ line: String) -> Int? {
        let chars = Array(line)
        guard let marker = chars.firstIndex(of: ChoiceDialog.claudeMarker),
              chars[..<marker].allSatisfy(\.isWhitespace)
        else { return nil }
        var column = marker + 1
        while column < chars.count, chars[column].isWhitespace { column += 1 }
        guard column < chars.count else { return nil }
        let digits = chars[column...].prefix(while: \.isNumber)
        if !digits.isEmpty, column + digits.count < chars.count, chars[column + digits.count] == "." {
            return nil
        }
        return column
    }

    /// One row's text split at its first run of two or more spaces into label and detail.
    private static func panelRow(_ text: String) -> PromptQuestion.Option? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        guard let gap = trimmed.range(of: #"\s{2,}"#, options: .regularExpression) else {
            return PromptQuestion.Option(label: collapsed(trimmed))
        }
        let detail = collapsed(trimmed[gap.upperBound...])
        return PromptQuestion.Option(label: collapsed(trimmed[..<gap.lowerBound]),
                                     detail: detail.isEmpty ? nil : detail)
    }

    private static func isBlank(_ line: String) -> Bool {
        line.allSatisfy(\.isWhitespace)
    }

    private static func isMarkerLine(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).first == ChoiceDialog.claudeMarker
    }

    /// A full-width box edge: a line that starts with at least 20 `─`. Not "nothing but `─`",
    /// because the panel's bottom edge is the composer's border, and claude draws the session's
    /// name into its right end (`──── 🤖 <name> ─`).
    private static func isRule(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix(panelRuleRun)
    }

    private static let panelRuleRun = String(repeating: "─", count: 20)

    private static func collapsed<S: StringProtocol>(_ text: S) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: Sign-in

    /// The OAuth sign-in screen: the paste-code prompt **and** an authorize URL above it that a
    /// phone can complete (`ClaudeSignInURL`).
    ///
    /// **The URL is hard-wrapped at the terminal's width with no space at the break**
    /// (`login-paste-code.captured.txt` wraps it across four 140-column lines), so it is
    /// rejoined from the line that starts it through the unbroken run of non-blank,
    /// whitespace-free lines after it. Whitespace-free is what stops the join at the first line
    /// of prose: a continuation never contains a space, and the paste-code prompt always does.
    ///
    /// **A screen with the prompt and no usable URL is not a sign-in card.** That covers a
    /// localhost redirect and a URL whose last line scrolled off — both fail `ClaudeSignInURL`,
    /// and the answer is the same "Waiting for you" as before rather than a button that opens a
    /// dead end.
    static func signIn(inViewport viewport: String) -> OpenPrompt? {
        let lines = viewport.components(separatedBy: "\n")
        guard let prompt = lines.lastIndex(where: { $0.contains(pasteCodeMarker) }),
              let start = lines[..<prompt].lastIndex(where: {
                  let text = $0.trimmingCharacters(in: .whitespaces)
                  return text.hasPrefix("https://") && text.contains("/oauth/authorize")
              })
        else { return nil }

        var joined = lines[start].trimmingCharacters(in: .whitespaces)
        var next = start + 1
        while next < prompt {
            let piece = lines[next].trimmingCharacters(in: .whitespaces)
            guard !piece.isEmpty, !piece.contains(where: \.isWhitespace) else { break }
            joined += piece
            next += 1
        }
        guard let parsed = ClaudeSignInURL.parse(joined) else { return nil }
        return .signIn(callID: ScreenPromptID.signIn(state: parsed.state),
                       url: parsed.url.absoluteString)
    }
}
