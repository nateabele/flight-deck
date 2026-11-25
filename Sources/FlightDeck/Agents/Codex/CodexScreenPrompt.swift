import FleetKit
import Foundation

/// Local TUI menus (including directory/hook trust) have no native server request.
/// The full numbered menu supplies both identity and the choices the phone can answer.
enum CodexScreenPrompt {
    /// The footers of codex's local menus. A numbered list with none of these under it is
    /// output, not a dialog. `enter confirm` is the startup hook review's
    /// (`hooks-review.captured.txt`, codex-cli 0.172.0: `enter confirm · esc skip`).
    static let footers = ["Press enter", "Enter to select", "enter confirm"]

    /// The title codex draws over its startup hook review. The lines between it and the rows
    /// say how many hooks are new or changed and what trusting them means, so they are the
    /// question the phone shows.
    static let hooksReviewTitle = "Hooks need review"

    static func read(_ viewport: String) -> OpenPrompt? {
        guard footers.contains(where: viewport.contains),
              let menu = ChoiceDialog.menu(inViewport: viewport, marker: ChoiceDialog.codexMarker) else { return nil }
        let lines = viewport.components(separatedBy: "\n")
        let marker = lines.lastIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("› ") }
        let firstRow = marker.flatMap { end in
            lines[...end].lastIndex {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return line.hasPrefix("1. ") || line.hasPrefix("› 1. ")
            }
        }
        // The last line above the options can be a heredoc terminator. Carry the whole
        // approval block, including the reason, environment and multi-line command.
        // Its contents also distinguish commands offering identical Yes/No choices.
        let approvalStart = firstRow.flatMap { row in
            lines[..<row].lastIndex {
                $0.trimmingCharacters(in: .whitespaces) == "Would you like to run the following command?"
            }
        }
        let hooksReviewStart = approvalStart == nil ? firstRow.flatMap { row in
            lines[..<row].lastIndex { $0.trimmingCharacters(in: .whitespaces) == hooksReviewTitle }
        } : nil
        let prompt: String
        let header: String?
        if let start = approvalStart, let end = firstRow {
            prompt = lines[start..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            header = "Command approval"
        } else if let start = hooksReviewStart, let end = firstRow {
            prompt = lines[(start + 1)..<end].map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: "\n")
            header = hooksReviewTitle
        } else {
            prompt = menu.prompt ?? "Codex is waiting for you to choose"
            header = nil
        }
        return .question(callID: ScreenPromptID.menu(prompt: "codex:" + prompt, labels: menu.rows.map(\.label)),
            [.init(header: header, question: prompt,
                   options: menu.rows.map { .init(label: $0.label, detail: $0.detail) }, allowsOther: false)])
    }
}
