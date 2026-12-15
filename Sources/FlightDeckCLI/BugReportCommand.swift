import FleetKit
import Foundation

/// `flightdeck bug-report`: opens a DRAFT of a report about Flight Deck itself, and says where one
/// stands. **There is no verb that sends one**: a person does that, in the app, after seeing the
/// files. `open` returns at once, so an agent never waits on a person's answer.
public enum BugReportCommand: Equatable {
    /// `session` and `intake` as typed; no session is the tab that asks.
    case open(kind: String, area: String, title: String, description: String, intake: String?, session: String?)
    case status(id: UUID)
}

enum BugReportArguments {
    static func parse(_ c: inout CLIArguments.Cursor, input: CLIInputs.MessageSource) throws -> CLICommand {
        let sub = try c.requirePositional("bug-report: missing subcommand (open or status)")
        let verb = "bug-report \(sub)"
        switch sub {
        case "open":
            var kind: String?, area: String?, title: String?, file: String?, intake: String?, session: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--kind": kind = try c.require(after: flag)
                case "--area": area = try c.require(after: flag)
                case "--title": title = try c.require(after: flag)
                case "--description-file": file = try c.require(after: flag)
                case "--intake": intake = try c.require(after: flag)
                case "--session": session = try c.require(after: flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
                }
            }
            let chosenKind = try choice(kind, "--kind", BugReportLimits.kinds, verb)
            let chosenArea = try choice(area, "--area", BugReportLimits.areas, verb)
            guard let title else { throw CLIUsageError("\(verb): --title is required") }
            guard let file else { throw CLIUsageError("\(verb): --description-file PATH is required (- reads stdin)") }
            let description: String
            if file == "-" {
                description = try input.readStdin()
            } else {
                do { description = try input.readFile(file) }
                catch { throw CLIUsageError("\(verb): cannot read the description from \(file)") }
            }
            let body = description.trimmingCharacters(in: .whitespacesAndNewlines)
            if let problem = BugReportLimits.problem(title: title, description: body) {
                throw CLIUsageError("\(verb): \(problem)")
            }
            return .bugReport(.open(kind: chosenKind, area: chosenArea, title: title, description: body,
                                    intake: intake, session: session))
        case "status":
            let token = try c.requirePositional("\(verb): missing the report's id, as bug-report open printed it")
            guard let id = UUID(uuidString: token) else {
                throw CLIUsageError("\(verb): requires the full id bug-report open printed, got \"\(token)\"")
            }
            return .bugReport(.status(id: id))
        default:
            throw CLIUsageError("bug-report: unknown subcommand \"\(sub)\" (open or status). Only a person can send a report, in the app.")
        }
    }

    private static func choice(_ value: String?, _ flag: String, _ allowed: [String], _ verb: String) throws -> String {
        let list = allowed.dropLast().joined(separator: ", ") + " or " + allowed.last!
        guard let value else { throw CLIUsageError("\(verb): \(flag) is required: \(list)") }
        guard allowed.contains(value) else { throw CLIUsageError("\(verb): \(flag) must be \(list), got \"\(value)\"") }
        return value
    }
}

enum BugReportOutput {
    /// One line for a script: the state, and a sent report's reference after it.
    static func state(_ report: WireBugReport) -> String {
        [report.state, report.reference].compactMap { $0 }.joined(separator: " ")
    }

    /// What `open` says on stderr, beside the id on stdout.
    static func note(_ report: WireBugReport) -> String {
        report.state == WireBugReport.sent
            ? "this tab's report about that area was already sent\(report.reference.map { " (\($0))" } ?? "")"
            : "Flight Deck is asking the person whether to send it; nothing is sent unless they press Send"
    }
}
