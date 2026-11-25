import FleetKit
import Foundation

/// `intake discard|archive|unarchive` and `project flight-control`: the intake's end of life and
/// the per-project switch that makes intakes possible at all.
public enum LifecycleCommand: Equatable {
    /// `confirmed` is `--yes`; without it the person at the terminal is asked first.
    /// `token` is `--token`, minted per invocation when absent.
    case discard(id: UUID, confirmed: Bool, token: UUID?)
    /// `confirmed` is `--yes`: stop a running round to archive. Without it a running round
    /// is asked about (`round_running`), exactly as the app asks "Stop and archive?".
    case archive(id: UUID, confirmed: Bool, token: UUID?)
    case unarchive(id: UUID, token: UUID?)
    /// `project` as typed, resolved by the runner against the fleet's projects.
    case flightControl(project: String, enabled: Bool)
    /// `intake archived P`: the project's archived intakes, a read. `project` as typed.
    case archived(project: String)
}

enum LifecycleArguments {
    /// `intake discard|archive|unarchive`, after `intake`: `sub` is the word already read.
    static func parseIntake(_ sub: String, _ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let verb = "intake \(sub)"
        if sub == "archived" {
            let project = try c.requirePositional("\(verb): missing project")
            return .lifecycle(.archived(project: project))
        }
        let raw = try c.requirePositional("\(verb): missing id")
        guard let id = UUID(uuidString: raw) else {
            throw CLIUsageError("\(verb): requires a full UUID, got \"\(raw)\"")
        }
        var confirmed = false
        var token: UUID?
        while let flag = c.nextFlag() {
            switch flag {
            case "--yes" where sub == "discard" || sub == "archive": confirmed = true
            case "--token":
                let value = try c.require(after: flag)
                guard let parsed = UUID(uuidString: value) else {
                    throw CLIUsageError("--token expects a UUID, got \"\(value)\"")
                }
                token = parsed
            default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
            }
        }
        switch sub {
        case "discard": return .lifecycle(.discard(id: id, confirmed: confirmed, token: token))
        case "archive": return .lifecycle(.archive(id: id, confirmed: confirmed, token: token))
        default: return .lifecycle(.unarchive(id: id, token: token))
        }
    }

    /// `project flight-control P on|off`, after `project`.
    static func parseProject(_ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("project: missing subcommand (flight-control)")
        guard sub == "flight-control" else { throw CLIUsageError("project: unknown subcommand \"\(sub)\"") }
        let project = try c.requirePositional("project flight-control: missing project")
        let state = try c.requirePositional("project flight-control: missing on or off")
        switch state {
        case "on": return .lifecycle(.flightControl(project: project, enabled: true))
        case "off": return .lifecycle(.flightControl(project: project, enabled: false))
        default: throw CLIUsageError("project flight-control: expected on or off, got \"\(state)\"")
        }
    }
}

/// What a lifecycle verb needs from the `CLIRunner` around it, as closures so it is driven in a
/// test with nothing else running (`InfraRunnerHooks`' reason).
struct LifecycleRunnerHooks {
    var send: (FleetCommand) -> Int
    var expect: (_ cid: Int, _ handler: @escaping (ServerFrame) -> Void) -> Void
    var out: (String) -> Void
    var err: (String) -> Void
    var finish: (Int32) -> Void
    /// The project `P` names, or nil after the runner has already reported why not and finished.
    var resolveProject: (String) -> UUID?
    /// Asks the person at the terminal; false when there is none (`SeedKeySteps.confirmOnTerminal`).
    var confirm: (String) -> Bool = { _ in false }
    var newToken: () -> UUID = { UUID() }
}

/// One lifecycle verb from request to exit. 0 done; 1 for the Mac's refusal, one sentence on
/// stderr (plus `{"ok":false,"code":…}` on stdout with `--json`); 2 for a declined or
/// unconfirmable discard, which is a usage matter, not the Mac's.
final class LifecycleCommandRunner {
    private let command: LifecycleCommand
    private let wantsJSON: Bool
    private let hooks: LifecycleRunnerHooks

    init(command: LifecycleCommand, wantsJSON: Bool, hooks: LifecycleRunnerHooks) {
        self.command = command
        self.wantsJSON = wantsJSON
        self.hooks = hooks
    }

    func start() {
        switch command {
        case .discard(let id, let confirmed, let token):
            guard confirmed || hooks.confirm("Discard this intake? It leaves the list. Nothing already written to tasks is undone.") else {
                hooks.err("flightdeck: not discarded: pass --yes to discard without being asked")
                return hooks.finish(2)
            }
            send(.intakeDiscard(id: id, token: token ?? hooks.newToken()))
        case .archive(let id, let confirmed, let token):
            let token = token ?? hooks.newToken()
            send(.intakeArchive(id: id, token: token, stopRunning: confirmed)) { [self] code in
                // The app asks "Stop and archive?" before it stops a round. The refusal changed
                // nothing, so the same token can carry the yes.
                guard code == "round_running", !confirmed else { return false }
                guard hooks.confirm("A round is running. Stop it and archive this intake?") else {
                    hooks.err("flightdeck: not archived: a round is running; pass --yes to stop it and archive")
                    hooks.finish(2)
                    return true
                }
                send(.intakeArchive(id: id, token: token, stopRunning: true))
                return true
            }
        case .unarchive(let id, let token):
            send(.intakeUnarchive(id: id, token: token ?? hooks.newToken()))
        case .flightControl(let token, let enabled):
            guard let project = hooks.resolveProject(token) else { return }
            send(.setFlightControl(project: project, enabled: enabled))
        case .archived:
            break // a read: `CLIRunner` sends it, there is nothing to confirm or word
        }
    }

    /// `handled` sees a refusal's code first and returns true when it dealt with it.
    private func send(_ wire: FleetCommand, handled: @escaping (String) -> Bool = { _ in false }) {
        let cid = hooks.send(wire)
        hooks.expect(cid) { [self] frame in
            if case .err(_, let code, let message) = frame {
                if handled(code) { return }
                hooks.err("flightdeck: \(message ?? Self.sentence(for: code))")
                if wantsJSON { hooks.out(Self.failureJSON(code, message)) }
                return hooks.finish(1)
            }
            if wantsJSON { hooks.out(#"{"ok":true}"#) }
            hooks.finish(0)
        }
    }

    /// The Mac's refusal codes for these ops, in plain words. An unknown code is printed as is.
    static func sentence(for code: String) -> String {
        switch code {
        case "unknown_intake": "no such intake"
        case "unknown_project": "no such project"
        case "release_in_progress": "that intake is being released; wait for it to finish"
        case "intake_released": "that intake is released; archive it instead of discarding it"
        case "round_running": "a round is running; pass --yes to stop it and archive"
        case "intake_moved_on": "that intake has already been discarded"
        case "not_allowed": "that is not allowed for this intake right now"
        case "flight_control_setup_failed": "Flight Control setup failed"
        case "out_of_scope": "this session is not permitted to do that"
        default: code
        }
    }

    private struct Failure: Encodable {
        let ok = false
        let code: String
        let message: String?
    }

    private static func failureJSON(_ code: String, _ message: String?) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: (try? encoder.encode(Failure(code: code, message: message))) ?? Data(), as: UTF8.self)
    }
}
