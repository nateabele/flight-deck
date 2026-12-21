import FleetKit
import Foundation

/// **An agent's folder-trust screen: how to recognise it from the terminal alone, and how it is
/// answered.**
///
/// Every agent that gates a folder asks before it has written a status file, a hook or a
/// transcript, so a tab sitting on that screen has nothing to say for itself — no activity, no
/// transcript for `flightdeck prompt` to read. The screen is the only witness, and this is the
/// per-agent grammar for reading it. The store's machinery (the `waiting` status, the card, the
/// answer) is agent-neutral and rides on `ScreenPromptReader.WorkspaceTrust`, which says in its
/// own fields how this agent wants to be answered (`keys`).
///
/// `nil` on an adapter (`AgentAdapter.trustScreen`) means the agent has no screen this build can
/// read, and a tab on it stays as unnamed as it always was.
protocol AgentTrustScreen: Sendable {
    /// The trust screen `viewport` shows, or nil for anything else. **Fails toward nothing**: a
    /// screen this cannot read fully produces no card, never a guess.
    func read(inViewport viewport: String) -> ScreenPromptReader.WorkspaceTrust?
    /// Whether Flight Deck may press a key on this screen for a person. Where it may not, the tab
    /// still says what it waits for, and no card is offered.
    var isAnswerable: Bool { get }
}

extension AgentTrustScreen {
    var isAnswerable: Bool { true }
}

/// claude's, unchanged: `ScreenPromptReader.workspaceTrust`, answered by arrow keys and Return.
struct ClaudeTrustScreen: AgentTrustScreen {
    func read(inViewport viewport: String) -> ScreenPromptReader.WorkspaceTrust? {
        ScreenPromptReader.workspaceTrust(inViewport: viewport)
    }
}

/// grok's: `GrokScreen.folderTrust`, answered by the key each row prints.
struct GrokTrustScreen: AgentTrustScreen {
    func read(inViewport viewport: String) -> ScreenPromptReader.WorkspaceTrust? {
        GrokScreen.folderTrust(inViewport: viewport)
    }
}

/// agy's, read and never answered: which keys it takes was not probed. It asks for every new
/// worktree, its yes covers that one folder, and nothing it writes says that it is asking, so
/// without this the tab reads idle.
///
/// ```text
/// Accessing workspace:
/// <folder>
/// Do you trust the contents of this project?
/// > Yes, I trust this folder
///   No, exit
///   ↑/↓ Navigate · enter Confirm
/// ```
/// Read as strictly as claude's: the header and the folder, the question, the two rows once each on
/// adjacent lines with one cursor, then the hint, and no `>` line below, which would be a composer.
struct GeminiTrustScreen: AgentTrustScreen {
    static let question = "Do you trust the contents of this project?"
    static let labels = ["Yes, I trust this folder", "No, exit"]

    let isAnswerable = false

    func read(inViewport viewport: String) -> ScreenPromptReader.WorkspaceTrust? {
        let lines = viewport.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = lines.lastIndex(of: ScreenPromptReader.accessingWorkspaceMarker),
              let (folder, next) = ScreenPromptReader.path(under: header, in: lines),
              let asked = lines[next...].firstIndex(of: Self.question)
        else { return nil }
        let marker = GeminiTextChannel.marker
        let rows = lines.indices[(asked + 1)...].compactMap { index -> (label: String, marked: Bool, line: Int)? in
            let marked = lines[index].first == marker
            let label = marked ? lines[index].dropFirst().trimmingCharacters(in: .whitespaces) : lines[index]
            return Self.labels.contains(label) ? (label, marked, index) : nil
        }
        guard rows.map(\.label) == Self.labels, rows[1].line == rows[0].line + 1,
              rows.filter(\.marked).count == 1, let focused = rows.firstIndex(where: \.marked)
        else { return nil }
        let below = lines[(rows[1].line + 1)...]
        guard below.contains(where: { $0.contains(GeminiTextChannel.navigateHint) }), !below.contains(where: { $0.first == marker })
        else { return nil }
        let text = "Trust \(folder)? Antigravity CLI will be able to read, edit, and execute files there."
        return ScreenPromptReader.WorkspaceTrust(
            folder: folder, rows: Self.labels, focused: focused,
            prompt: .question(callID: ScreenPromptID.menu(prompt: text, labels: Self.labels),
                              [PromptQuestion(question: text, options: Self.labels.map { PromptQuestion.Option(label: $0) })]))
    }
}
