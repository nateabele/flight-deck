import Foundation

/// One thing the person could say next, as a key beside the terminal. Pressing it types `says`.
public struct GuideKey: Codable, Equatable, Sendable {
    public var label: String
    public var says: String
    public var note: String?

    public init(label: String, says: String, note: String? = nil) {
        self.label = label
        self.says = says
        self.note = note
    }
}

/// What an agent may change on the stage. The plan is not among them: the stage reads it from the brief.
public enum StageChange: Codable, Equatable, Sendable {
    /// The keys for this reply. Empty takes back the ones sent before.
    case keys([GuideKey])
    /// The product, running on this Mac, or a document of it as a file URL.
    case show(URL)
    /// What is being built now. Nil when nothing is.
    case building(String?)
}

/// Why a change was refused, in one sentence the agent can act on.
public struct StageRefusal: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// What may go on the stage. Checked by `fd-guide`, so a refusal needs no app, and again by the app,
/// which takes nothing on trust from a socket.
public enum StageRules {
    /// The files an agent may put on the stage.
    public static let documents: Set = ["html", "htm", "md", "markdown"]
    public static let maxKeys = 4, maxLabel = 24, maxSays = 300, maxNote = 40, maxBuilding = 100

    /// `change` with its text trimmed, or a `StageRefusal`.
    public static func check(_ change: StageChange) throws -> StageChange {
        switch change {
        case .keys(let keys):
            guard keys.count <= maxKeys else { throw StageRefusal("Send at most \(maxKeys) keys.") }
            return .keys(try keys.map(check))
        case .show(let url):
            if url.isFileURL {
                guard documents.contains(url.pathExtension.lowercased()) else { throw StageRefusal("Of files, only HTML and Markdown can be shown.") }
                guard FileManager.default.isReadableFile(atPath: url.path) else { throw StageRefusal("There is no file at \(url.path).") }
                return .show(url.standardizedFileURL)
            }
            guard isLocal(url) else {
                throw StageRefusal("Only a page this Mac serves can be shown, http on localhost, 127.0.0.1 or [::1], or an HTML or Markdown file of the product.")
            }
            return change
        case .building(let text):
            let text = try text.map { try line($0, "The text after `building`", max: maxBuilding) } ?? ""
            return .building(text.isEmpty ? nil : text)
        }
    }

    private static func check(_ key: GuideKey) throws -> GuideKey {
        let label = try line(key.label, "A key’s label", max: maxLabel)
        let says = try line(key.says, "What a key says", max: maxSays)
        let note = try key.note.map { try line($0, "A key’s note", max: maxNote) } ?? ""
        guard !label.isEmpty, !says.isEmpty else { throw StageRefusal("Every key needs a label and something to say.") }
        // At the start of a prompt these run a command. A key only ever types a sentence.
        guard !says.hasPrefix("/"), !says.hasPrefix("!") else { throw StageRefusal("A key says a sentence, so it cannot start with / or !.") }
        // Flight Deck's own messages start so, and neither the agent nor the gate takes them for the person's.
        guard says.range(of: ownPrefix, options: [.caseInsensitive, .anchored]) == nil else {
            throw StageRefusal("A key speaks for the person, so it cannot start with “\(ownPrefix)”.")
        }
        // One that looks like the approve button would type words and approve nothing.
        guard !ownButtons.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) else {
            throw StageRefusal("“\(label)” is Flight Deck’s own button, so a key cannot be called that.")
        }
        return GuideKey(label: label, says: says, note: note.isEmpty ? nil : note)
    }

    /// Flight Deck's own buttons on the stage.
    public static let approve = "Looks right", approveChange = "Approve the change", keepOldPlan = "Keep the old plan"
    private static let ownButtons = [approve, approveChange, keepOldPlan]
    /// How every message Flight Deck itself sends a guided agent starts.
    public static let ownPrefix = "Flight Deck guide:"

    static func line(_ text: String, _ what: String, max: Int) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(where: { $0.isNewline || $0 == "\t" }) else { throw StageRefusal("\(what) must be one line.") }
        guard VisibleText.isVisible(text) else { throw StageRefusal("\(what) holds a character that cannot be seen.") }
        guard text.count <= max else { throw StageRefusal("\(what) can have at most \(max) characters.") }
        return text
    }

    /// Whether `url` is a page served by this Mac. The panel holds every page it opens to this, and not
    /// only the first: one on this Mac could lead anywhere.
    public static func isLocal(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.scheme?.lowercased() == "http",
              parts.user == nil, parts.password == nil, let host = parts.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
    }

    /// The last page on this Mac that a reply names, for an agent that has made a product and forgot
    /// `fd-guide show`. It was named in the terminal and nowhere else, half an hour after the skill had said so.
    public static func localPage(in reply: String) -> URL? {
        guard let pattern = try? NSRegularExpression(pattern: #"http://[^\s<>"'`*)\]}]+"#) else { return nil }
        let whole = NSRange(reply.startIndex..., in: reply)
        return pattern.matches(in: reply, range: whole).reversed().lazy.compactMap { match -> URL? in
            guard let range = Range(match.range, in: reply) else { return nil }
            var text = String(reply[range])
            while let last = text.last, ".,;:!?".contains(last) { text.removeLast() }
            return URL(string: text).flatMap { isLocal($0) ? $0 : nil }
        }.first
    }

    // MARK: Standard keys

    /// The keys for a reply whose agent sent none: one set after a question, another otherwise.
    public static func standardKeys(afterQuestion: Bool) -> [GuideKey] {
        afterQuestion
            ? [GuideKey(label: "You decide", says: "You decide."),
               GuideKey(label: "Give me an example", says: "Give me an example."),
               GuideKey(label: "Why do you ask?", says: "Why do you ask?")]
            : [GuideKey(label: "What’s next?", says: "What’s next?"),
               GuideKey(label: "Explain what you did", says: "Explain what you did.")]
    }

    /// The keys for a question asked before there is a plan, "What would you like to make?" first of all.
    /// Flight Deck's own, so that claude can ask it with no command before its first words. One key, and it
    /// answers nothing: whatever else stood here ("A small business", "An event") was a guess at somebody
    /// who had said nothing yet, and read as the list of what can be made.
    public static let openingKeys = [
        GuideKey(label: "Help me find an idea", says: "I’m not sure yet. Help me find an idea."),
    ]

    /// Whether a reply ends by asking the person something.
    public static func asks(_ reply: String) -> Bool { TurnJudge.endsOnQuestion(reply) }

    // MARK: On the way to the app

    /// A change as the one argument `fd-guide` hands on through `flightdeck` and the control socket.
    /// Text there, because FleetKit is compiled for the phone too and GuideKit is not.
    public static func text(_ change: StageChange) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(change)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The change in `text`, checked. Throws a `StageRefusal` for anything else.
    public static func read(_ text: String) throws -> StageChange {
        guard let change = try? JSONDecoder().decode(StageChange.self, from: Data(text.utf8)) else {
            throw StageRefusal("That is no change to the stage.")
        }
        return try check(change)
    }
}
