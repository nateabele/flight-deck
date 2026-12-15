import Foundation

/// The sentences about a draft that an agent wrote: who wrote it, what it is about, and its text
/// with nothing in it that a reader cannot see. Pure, so each is a line in a test.
enum BugReportWords {
    /// An agent's text as a person can check it. What is sent is what the sheet shows, so text that
    /// would go without showing (zero-width and direction characters, control codes) is taken out,
    /// and a gap that would push the rest out of sight is closed.
    static func visible(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            switch scalar {
            case "\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}": out.append("\n")
            case "\t": out.append(contentsOf: "    ".unicodeScalars)
            // Braille's blank is a symbol to Unicode and a space to the eye.
            case "\u{2800}": out.append(" ")
            // The place of a picture, and a note with no head: symbols that draw nothing.
            case "\u{FFFC}", "\u{1D159}": continue
            default:
                if scalar.properties.isDefaultIgnorableCodePoint { continue }
                switch scalar.properties.generalCategory {
                case .control, .format, .surrogate, .privateUse, .unassigned: continue
                case .spaceSeparator: out.append(" ")
                default: out.append(scalar)
                }
            }
        }
        return String(out)
            .replacingOccurrences(of: " {13,}", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " +\n", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func line(_ text: String) -> String {
        visible(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A tab's or a request's title inside a sentence. An agent can name its own tab, so this is
    /// its text too.
    static func name(_ title: String) -> String {
        let title = line(title)
        return "“\(title.count > 60 ? title.prefix(59) + "…" : title)”"
    }

    /// Who asks. `tab` is the title of the opener's tab, nil once it is closed.
    static func writer(opener: UUID?, tab: String?) -> String {
        guard opener != nil else { return "a command that ran outside any tab" }
        return tab.map { "the agent in \(name($0))" } ?? "an agent in a tab that is closed now"
    }

    static func about(_ draft: BugReportDraft, tab: String?, intake: String?) -> String? {
        var parts: [String] = []
        if draft.session != nil { parts.append(tab.map { "tab \(name($0))" } ?? "a tab that is closed now") }
        if draft.intake != nil { parts.append(intake.map { "planning request \(name($0))" } ?? "a planning request that is not here") }
        return parts.isEmpty ? nil : "About: " + parts.joined(separator: ", ")
    }

    /// Kind and area, which are sent too.
    static func filed(_ kind: BugReportDraft.Kind, _ area: BugReportDraft.Area) -> String {
        let part = switch area {
        case .planning: "planning"
        case .tasks: "tasks and their agents"
        case .tabs: "tabs"
        case .phone: "the phone app"
        case .hosts: "other machines"
        case .guided: "guided mode"
        case .other: "Flight Deck"
        }
        return "Filed as: " + (kind == .bug ? "something went wrong with \(part)" : "trouble using \(part)")
    }

    /// The names this Mac knows are replaced in these too; the others are not, and only a reader can
    /// tell.
    static func namesStay(_ texts: [String]) -> String? {
        guard let last = texts.last else { return nil }
        let list = texts.count == 1 ? last : texts.dropLast().joined(separator: ", ") + " and " + last
        return "Names or private details inside \(list), and in your own title and description, may remain, because Flight Deck removes only those it recognizes."
    }

    /// A stretch of the text that goes out. `isReplaced` marks what the redactor put in.
    struct Piece: Equatable, Sendable { var text: String; var isReplaced: Bool }

    /// `sent` cut where it differs from what was `written`, word by word.
    static func pieces(written: String, sent: String) -> [Piece] {
        func words(_ text: String) -> [Substring] {
            var out: [Substring] = [], start = text.startIndex
            var at = start
            while at < text.endIndex {
                let next = text.index(after: at)
                if next == text.endIndex || text[next].isWhitespace != text[at].isWhitespace { out.append(text[start..<next]); start = next }
                at = next
            }
            return out
        }
        let after = words(sent)
        let replaced = Set(after.difference(from: words(written)).insertions.map { if case .insert(let offset, _, _) = $0 { offset } else { -1 } })
        var out: [Piece] = []
        for (index, word) in after.enumerated() {
            let isReplaced = replaced.contains(index) && word.contains { !$0.isWhitespace }
            if out.last?.isReplaced == isReplaced { out[out.count - 1].text += word } else { out.append(Piece(text: String(word), isReplaced: isReplaced)) }
        }
        return out
    }
}
