import Foundation

// `bugReport.open` and `bugReport.status`: `flightdeck bug-report`, asked of the Mac over the local
// control socket. Local only: a phone never sends them, and the Mac answers a phone `out_of_scope`.
//
//     op                 request                                                              reply
//     bugReport.open     {report:{kind, area, title, description, session?, intake?}}         bugReport {report:{WireBugReport}}
//     bugReport.status   {id}                                                                 bugReport {report:{WireBugReport}}
//
// **There is no op that sends a report.** `open` makes a draft and a person sends it from the
// app's own sheet, after seeing its files. A `bugReport.send` would let any agent mail out a
// description of someone's projects on its own word.

/// What an agent may ask to have reported. `kind` and `area` are strings, so a value this Mac does
/// not know gets an error reply rather than a dropped socket.
public struct WireBugReportDraft: Codable, Equatable, Sendable {
    public var kind: String
    public var area: String
    public var title: String
    public var description: String
    /// The tab the report is about. Absent: the tab that asks.
    public var session: UUID?
    public var intake: String?

    public init(kind: String, area: String, title: String, description: String,
                session: UUID? = nil, intake: String? = nil) {
        self.kind = kind; self.area = area; self.title = title; self.description = description
        self.session = session; self.intake = intake
    }
}

/// Where a report stands. `state` is `drafted` (a person has not answered yet), `sent` (then
/// `reference` is set) or `declined`.
public struct WireBugReport: Codable, Equatable, Sendable {
    public static let drafted = "drafted", sent = "sent", declined = "declined"

    public var id: UUID
    public var state: String
    public var reference: String?

    public init(id: UUID, state: String, reference: String? = nil) {
        self.id = id; self.state = state; self.reference = reference
    }
}

/// The contract's values and limits (`services/bug-report/README.md`), once, for the CLI, the Mac
/// and the sheet to agree on.
public enum BugReportLimits {
    public static let kinds = ["bug", "struggle"]
    public static let areas = ["planning", "tasks", "tabs", "phone", "hosts", "guided", "other"]
    public static let title = 200, description = 5_000, contact = 200

    /// Counted in UTF-16 units, the most any counting gives: the server is JavaScript, whose
    /// `length` is this, and a text counted shorter here would pass the sheet and be refused there.
    public static func length(_ text: String) -> Int { text.utf16.count }

    /// Why this text cannot be a report, as a sentence, or nil when it can.
    public static func problem(title: String, description: String, contact: String? = nil) -> String? {
        func blank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }
        if blank(title) { return "The title is empty." }
        if blank(description) { return "The description is empty." }
        for (name, text, limit) in [("title", title, Self.title), ("description", description, Self.description),
                                    ("email", contact ?? "", Self.contact)] where length(text) > limit {
            return "The \(name) is \(length(text)) characters long. The limit is \(limit)."
        }
        return nil
    }
}
