import FleetKit
import Foundation

// `flightdeck intake edit|link|unlink|undo|redo` (Flight Control review edits): parsing, the read that
// turns a task's title into its node id, the one `intake.reviewEdit` each verb sends, and what it
// prints. The Mac applies the edit through the amendments its own task views use.

/// A parsed review edit. `intake` as typed (the runner resolves it, `CLIIntakeResolver`); `task` and `other` as
/// typed: a node id, a shown id or an exact title.
public struct IntakeEditCommand: Equatable {
    public enum Action: Equatable {
        /// Field name to value; an empty value clears the field.
        case set(fields: [String: String])
        case link
        case unlink
        case undo
        case redo
    }

    public var intake: String
    public var action: Action
    public var task: String?
    public var other: String?
    /// `--token`; absent, the runner mints a fresh one per invocation.
    public var token: UUID?

    public init(intake: String, action: Action, task: String? = nil, other: String? = nil, token: UUID? = nil) {
        self.intake = intake; self.action = action; self.task = task; self.other = other; self.token = token
    }
}

enum IntakeEditArguments {
    /// The fields a review edit can name; the Mac says which of them a given task takes.
    static let fields = ["title", "description", "acceptance", "priority", "labels", "type", "estimate"]

    static func parse(_ sub: String, _ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let verb = "intake \(sub)"
        let intake = try c.requirePositional("\(verb): missing intake")
        let task = sub == "undo" || sub == "redo" ? nil : try c.requirePositional("\(verb): missing task (its id or exact title)")
        var fields: [String: String] = [:]
        var other: String?
        var edit: UUID?
        while let flag = c.nextFlag() {
            switch (sub, flag) {
            case ("edit", "--field"):
                let pair = try c.require(after: flag)
                guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else {
                    throw CLIUsageError("\(verb): --field expects name=value, got \"\(pair)\"")
                }
                let name = String(pair[..<eq])
                guard Self.fields.contains(name) else {
                    throw CLIUsageError("\(verb): unknown field \"\(name)\" (\(Self.fields.joined(separator: ", ")))")
                }
                guard fields[name] == nil else { throw CLIUsageError("\(verb): --field \(name) given twice") }
                fields[name] = String(pair[pair.index(after: eq)...])
            case ("link", "--needs"), ("unlink", "--needs"):
                guard other == nil else { throw CLIUsageError("\(verb): --needs given twice") }
                other = try c.require(after: flag)
            case (_, "--token"):
                let raw = try c.require(after: flag)
                guard let uuid = UUID(uuidString: raw) else { throw CLIUsageError("\(verb): --token expects a UUID, got \"\(raw)\"") }
                edit = uuid
            default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
            }
        }
        try c.end(verb: verb)
        switch sub {
        case "edit":
            guard !fields.isEmpty else { throw CLIUsageError("intake edit: give at least one --field name=value") }
            return .intakeEdit(IntakeEditCommand(intake: intake, action: .set(fields: fields), task: task, token: edit))
        case "link", "unlink":
            guard let other else { throw CLIUsageError("\(verb): --needs OTHER is required") }
            return .intakeEdit(IntakeEditCommand(intake: intake, action: sub == "link" ? .link : .unlink, task: task, other: other, token: edit))
        default:
            return .intakeEdit(IntakeEditCommand(intake: intake, action: sub == "undo" ? .undo : .redo, token: edit))
        }
    }
}

/// Which task a typed name means, among the review's own.
enum IntakeEditResolver {
    enum Failure: Error, Equatable {
        case notFound(String)
        case ambiguous(String, [WireReviewTask])
    }

    /// Its node id (`id`), the id a person sees (`shownID`), or an exact title. A dropped task
    /// answers only when nothing kept does: it can't be edited, but the Mac says so.
    static func task(_ name: String, in tasks: [WireReviewTask]) -> Result<WireReviewTask, Failure> {
        if let hit = tasks.first(where: { $0.id == name }) ?? tasks.first(where: { $0.shownID == name }) { return .success(hit) }
        let titled = tasks.filter { $0.title == name }
        let kept = titled.filter { !$0.isDropped }
        switch (kept.count, titled.count) {
        case (1, _): return .success(kept[0])
        case (0, 1): return .success(titled[0])
        case (0, 0): return .failure(.notFound(name))
        default: return .failure(.ambiguous(name, kept.isEmpty ? titled : kept))
        }
    }
}

struct IntakeEditRunnerHooks {
    let send: (FleetCommand) -> Int
    let request: (FleetRequest) -> Int
    let expect: (Int, @escaping (ServerFrame) -> Void) -> Void
    let out: (String) -> Void
    let err: (String) -> Void
    let finish: (Int32) -> Void
}

/// One review-edit verb from the read to the exit. Exit 0 once the Mac took the edit, 1 for a
/// refusal (one sentence on stderr; `--json` also prints the code), 2 for a task name that
/// matches none or several.
final class IntakeEditRunner {
    private let command: IntakeEditCommand
    private let id: UUID
    private let wantsJSON: Bool
    private let hooks: IntakeEditRunnerHooks
    private let token: UUID
    private var finished = false

    init(command: IntakeEditCommand, id: UUID, wantsJSON: Bool, hooks: IntakeEditRunnerHooks, token: UUID = UUID()) {
        self.command = command
        self.id = id
        self.wantsJSON = wantsJSON
        self.hooks = hooks
        self.token = command.token ?? token
    }

    func start() {
        switch command.action {
        case .undo: return send(task: nil, other: nil, said: "undid the last review edit")
        case .redo: return send(task: nil, other: nil, said: "redid the last undone review edit")
        default: break
        }
        let cid = hooks.request(.intakeReview(id: id))
        hooks.expect(cid) { frame in
            guard !self.finished else { return }
            switch frame {
            case .intakeReview(_, let review): self.resolved(review.tasks)
            case .err(_, let code, _): self.refused(code)
            default: self.refused("unexpected_reply")
            }
        }
    }

    private func resolved(_ tasks: [WireReviewTask]) {
        guard let task = pick(command.task, in: tasks) else { return }
        switch command.action {
        case .set(let fields):
            send(task: task.id, other: nil, said: "edited \(task.title): \(fields.keys.sorted().joined(separator: ", "))")
        case .link, .unlink:
            guard let other = pick(command.other, in: tasks) else { return }
            let said = command.action == .link ? "\(task.title) now needs \(other.title)" : "\(task.title) no longer needs \(other.title)"
            send(task: task.id, other: other.id, said: said)
        case .undo, .redo:
            break
        }
    }

    private func pick(_ name: String?, in tasks: [WireReviewTask]) -> WireReviewTask? {
        guard let name else { return nil }
        switch IntakeEditResolver.task(name, in: tasks) {
        case .success(let task): return task
        case .failure(.notFound(let name)):
            fail("no task in this review matches \"\(name)\"", code: "unknown_task", exit: 2)
        case .failure(.ambiguous(let name, let matches)):
            let lines = matches.map { "  \($0.id)  \($0.title)" }
            fail((["\"\(name)\" matches \(matches.count) tasks, so name one by id:"] + lines).joined(separator: "\n"), code: "ambiguous_task", exit: 2)
        }
        return nil
    }

    private func send(task: String?, other: String?, said: String) {
        let (action, fields): (String, [String: String]?) = switch command.action {
        case .set(let fields): ("set", fields)
        case .link: ("link", nil)
        case .unlink: ("unlink", nil)
        case .undo: ("undo", nil)
        case .redo: ("redo", nil)
        }
        let cid = hooks.send(.intakeReviewEdit(id: id, token: token, action: action, task: task, fields: fields, other: other))
        hooks.expect(cid) { frame in
            guard !self.finished else { return }
            switch frame {
            case .ack:
                self.hooks.out(self.wantsJSON ? CLIOutput.json(Done(ok: true, action: action, task: task, other: other)) : said)
                self.finish(0)
            case .err(_, let code, _): self.refused(code)
            default: self.refused("unexpected_reply")
            }
        }
    }

    private struct Done: Encodable {
        var ok: Bool
        var action: String
        var task: String?
        var other: String?
    }

    private struct Refusal: Encodable {
        var ok = false
        var code: String
        var message: String
    }

    private func refused(_ code: String) { fail(Self.sentence(code), code: code, exit: 1) }

    private func fail(_ message: String, code: String, exit: Int32) {
        guard !finished else { return }
        if wantsJSON { hooks.out(CLIOutput.json(Refusal(code: code, message: message))) }
        hooks.err("flightdeck: \(message)")
        finish(exit)
    }

    private func finish(_ code: Int32) {
        guard !finished else { return }
        finished = true
        hooks.finish(code)
    }

    /// The refusal in plain words. A sentence the plan's own checks gave arrives after `refused: `.
    static func sentence(_ code: String) -> String {
        if code.hasPrefix(RoundsRefusal.prefix) { return String(code.dropFirst(RoundsRefusal.prefix.count)) }
        return switch code {
        case "unknown_intake": "No such intake."
        case "not_in_review", "intake_moved_on": "That intake is not in review, so its tasks can't be edited."
        case "unknown_task": "That task is not in this plan."
        case "unknown_field": "That is not a field a task has."
        case "no_fields": "Name at least one field to change."
        case "not_editable": "That task or field can't be edited in review."
        case "empty_title": "A task needs a title."
        case "bad_estimate": "Give the estimate in whole minutes."
        case "cycle": "That dependency would make the plan go round in a circle."
        case "same_task": "A task can't depend on itself."
        case "duplicate_link": "That dependency is already in the plan."
        case "no_such_link": "There is no such dependency to remove."
        case "nothing_to_undo": "There is no review edit to undo."
        case "nothing_to_redo": "There is no undone review edit to redo."
        case "stale": "The review has changed since that edit, so it can't be undone."
        case "unknown_action": "This Flight Deck is too old for that edit; update it."
        default: code
        }
    }
}
