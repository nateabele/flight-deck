import FleetKit
import Foundation
import HostKit

// `flightdeck infra up|down|ls|doctor|extend|budget` (cloud infra hosts, spec §8.4 and §10): parsing,
// the request each verb sends, and everything it prints. The app owns every credential, the
// OpenTofu state and the budget (InfraControlWire.swift), so the CLI only names what it wants.

/// A parsed `flightdeck infra` subcommand.
public enum InfraCommand: Equatable {
    case up(name: String)
    /// `down NAME`, or `down --orphan KIND:ID` for one resource `ls --orphans` found.
    case down(name: String?, orphan: String?)
    case ls(orphans: Bool)
    case doctor
    /// `by` as written (`1h`); already checked to parse, and sent as seconds.
    case extend(name: String, by: String)
    /// The calling tab's session budget.
    case budget(InfraRequest.BudgetAction)
    /// The deploy key `[infra.<name>] seed` uses: `show`, `register`, `rotate` or `remove`.
    /// `yes` runs the GitHub steps without asking (each is still printed first).
    case seedKey(name: String, action: SeedKeyVerb, yes: Bool)

    public enum SeedKeyVerb: String, Equatable { case show, register, rotate, remove }

    func request(cwd: String) -> InfraRequest {
        switch self {
        case .up(let name): return .up(name: name, cwd: cwd)
        // The wire's `name` is ignored, and sent empty, when `orphanID` is set.
        case .down(let name, let orphan): return .down(name: orphan == nil ? name ?? "" : "", orphanID: orphan)
        case .ls(let orphans): return .list(orphans: orphans)
        case .doctor: return .doctor
        case .extend(let name, let by): return .extend(name: name, seconds: HostKit.Duration.parse(by)?.seconds ?? 0)
        case .budget(let action): return .budget(action)
        case .seedKey(let name, let verb, _):
            let action: InfraRequest.SeedKeyAction = switch verb {
            case .show: .show
            case .register: .create
            case .rotate: .rotate
            case .remove: .remove
            }
            return .seedKey(name: name, cwd: cwd, action: action)
        }
    }
}

enum InfraArguments {
    static func parse(_ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("infra: missing subcommand (up, down, ls, doctor, extend, budget or seed-key)")
        switch sub {
        case "up":
            return .infra(.up(name: try c.requirePositional("infra up: missing machine name")))
        case "down":
            let name = c.optionalPositional()
            var orphan: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--orphan": orphan = try c.require(after: flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: "infra down")
                }
            }
            // Exactly one: a name and an orphan together would leave which to destroy a guess.
            guard (name == nil) != (orphan == nil) else {
                throw CLIUsageError("infra down: give a machine name or --orphan KIND:ID, not both or neither")
            }
            return .infra(.down(name: name, orphan: orphan))
        case "ls":
            var orphans = false
            while let flag = c.nextFlag() {
                switch flag {
                case "--orphans": orphans = true
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: "infra ls")
                }
            }
            return .infra(.ls(orphans: orphans))
        case "doctor":
            return .infra(.doctor)
        case "extend":
            let name = try c.requirePositional("infra extend: missing machine name")
            let by = try c.requirePositional("infra extend: missing duration (e.g. 1h, 30m)")
            // The same grammar `ttl` is written in, so a typo is refused here rather than
            // extending by zero.
            guard HostKit.Duration.parse(by) != nil else {
                throw CLIUsageError("infra extend: duration must be like 30m, 1h or 1h30m, got \"\(by)\"")
            }
            return .infra(.extend(name: name, by: by))
        case "budget":
            return .infra(.budget(try budgetAction(&c)))
        case "seed-key":
            let name = try c.requirePositional("infra seed-key: missing machine name")
            var verb = InfraCommand.SeedKeyVerb.show
            if let word = c.optionalPositional() {
                guard let v = InfraCommand.SeedKeyVerb(rawValue: word) else {
                    throw CLIUsageError("infra seed-key: unknown action \"\(word)\" (show, register, rotate or remove)")
                }
                verb = v
            }
            var yes = false
            while let flag = c.nextFlag() {
                switch flag {
                case "--yes", "-y": yes = true
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: "infra seed-key")
                }
            }
            return .infra(.seedKey(name: name, action: verb, yes: yes))
        default:
            throw CLIUsageError("infra: unknown subcommand \"\(sub)\"")
        }
    }
}

extension InfraArguments {
    /// `[show]`, `[set] USD`, `renew [USD]`, `clear`: a bare amount sets, as `/budget 20` does.
    static func budgetAction(_ c: inout CLIArguments.Cursor) throws -> InfraRequest.BudgetAction {
        let action: InfraRequest.BudgetAction
        switch c.optionalPositional() {
        case nil, "show": action = .show
        case "set": action = .set(usd: try usd(c.requirePositional("infra budget set: missing amount (e.g. 20)")))
        case "renew": action = .renew(usd: try c.optionalPositional().map(usd))
        case "clear", "off": action = .clear
        case let amount?: action = .set(usd: try usd(amount))
        }
        if let extra = c.optionalPositional() { throw CLIUsageError("infra budget: unexpected \"\(extra)\"") }
        if let flag = c.nextFlag() { throw CLIArguments.Cursor.unknownFlag(flag, in: "infra budget") }
        return action
    }

    /// `20`, `7.50`, `$7.50`: positive and finite, so a typo never sets a zero or unbounded cap.
    static func usd(_ text: String) throws -> Double {
        let digits = text.hasPrefix("$") ? String(text.dropFirst()) : text
        guard let value = Double(digits), value.isFinite, value > 0 else {
            throw CLIUsageError("infra budget: the amount must be positive dollars like 20 or 7.50, got \"\(text)\"")
        }
        return value
    }
}

/// What an infra verb needs from the `CLIRunner` around it, as closures so it is driven frame
/// by frame in a test with nothing else running (`DelegateRunnerHooks`' reason).
struct InfraRunnerHooks {
    var send: (FleetRequest) -> Int
    /// Registers the handler for every frame on `cid` (`up` and `down` draw several).
    var expect: (_ cid: Int, _ handler: @escaping (ServerFrame) -> Void) -> Void
    var out: (String) -> Void
    var err: (String) -> Void
    var finish: (Int32) -> Void
    /// Asks the person at the terminal; false when there is none (`SeedKeySteps.confirmOnTerminal`).
    var confirm: (String) -> Bool = { _ in false }
    /// Runs a command (`gh`) and returns its status and combined output.
    var exec: ([String]) -> (status: Int32, output: String) = { _ in (127, "not available") }
}

/// One `infra` verb from request to exit.
///
/// Exit statuses: 0 done; **125** for any `infra_*` refusal, after its `flightdeck:` lines, as
/// a delegation failure is; 1 for anything else (a failing `doctor` check, a stray reply);
/// 130 for Ctrl-C during `up`, which leaves the app creating the machine.
final class InfraCommandRunner {
    private let command: InfraCommand
    private let cwd: String
    private let wantsJSON: Bool
    private let hooks: InfraRunnerHooks
    private var finished = false
    /// The cost line `up` already printed from its `cost:` progress, so the machine that ends
    /// the stream does not print it twice.
    private var printedCost: String?

    init(command: InfraCommand, cwd: String, wantsJSON: Bool, hooks: InfraRunnerHooks) {
        self.command = command
        self.cwd = cwd
        self.wantsJSON = wantsJSON
        self.hooks = hooks
    }

    func start() {
        let cid = hooks.send(.infra(command.request(cwd: cwd)))
        hooks.expect(cid) { frame in
            guard !self.finished else { return }
            switch frame {
            case .infraProgress(_, let line):
                if line.hasPrefix("cost: ") {
                    let cost = String(line.dropFirst("cost: ".count))
                    self.printedCost = cost
                    self.hooks.err("flightdeck: \(cost)")
                } else {
                    self.hooks.err("flightdeck: \(line)")
                }
            case .infraMachine(_, let machine):
                if self.printedCost != machine.costLine { self.hooks.err("flightdeck: \(machine.costLine)") }
                self.hooks.out(self.wantsJSON ? CLIOutput.json(machine) : InfraOutput.table([machine]))
                self.finish(0)
            case .infraDone:
                if self.wantsJSON { self.hooks.out("{}") }
                self.finish(0)
            case .infraList(_, let machines, let orphans, let unreadable):
                if self.wantsJSON {
                    self.hooks.out(CLIOutput.json(InfraOutput.Listing(machines: machines, orphans: orphans, unreadable: unreadable)))
                } else {
                    self.hooks.out(InfraOutput.table(machines))
                    if case .ls(true) = self.command {
                        self.hooks.out(InfraOutput.orphans(orphans, unreadable: unreadable))
                    }
                }
                self.finish(0)
            case .infraSeedKey(_, let key):
                if self.wantsJSON {
                    self.hooks.out(CLIOutput.json(key))
                    return self.finish(0)
                }
                guard case .seedKey(let name, let verb, let yes) = self.command else { return self.refused("unexpected_reply", nil) }
                self.finish(SeedKeySteps(key: key, machine: name, verb: verb, yes: yes, hooks: self.hooks).run())
            case .infraBudget(_, let budget):
                self.hooks.out(self.wantsJSON ? CLIOutput.json(budget) : budget.line)
                self.finish(0)
            case .infraDoctor(_, let checks):
                self.hooks.out(self.wantsJSON ? CLIOutput.json(checks) : InfraOutput.doctor(checks))
                self.finish(checks.allSatisfy(\.ok) ? 0 : 1)
            case .err(_, let code, let message):
                self.refused(code, message)
            default:
                self.refused("unexpected_reply", nil)
            }
        }
    }

    /// Ctrl-C. During `up` the app carries on creating the machine — a half-created machine
    /// must never be abandoned because its reader went away — so this says how to cancel it.
    func interrupt() {
        guard !finished else { return }
        if case .up(let name) = command {
            hooks.err("flightdeck: still creating \(name) in Flight Deck; `flightdeck infra down \(name)` to cancel")
        }
        finish(130)
    }

    /// Every line of the message, each as `flightdeck: …`: a preflight refusal is one failing
    /// check per line, each with its fix.
    private func refused(_ code: String, _ message: String?) {
        let text = message.flatMap { $0.isEmpty ? nil : $0 } ?? DelegateCommandRunner.line(code: code, message: nil)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) { hooks.err("flightdeck: \(line)") }
        finish(code.hasPrefix("infra_") ? 125 : 1)
    }

    private func finish(_ status: Int32) {
        guard !finished else { return }
        finished = true
        hooks.finish(status)
    }
}

/// Everything the infra verbs print for a human, as strings.
enum InfraOutput {
    /// `ls --json`: the frame's three parts, by name.
    struct Listing: Encodable {
        let machines: [WireInfraMachine]
        let orphans: [String]
        let unreadable: [String: String]
    }

    /// `NAME CLOUD TYPE STATE NET $/H SPENT TTL`, and a `TOTAL` row once there is more than
    /// nothing to add up. Every dollar figure is an estimate, so spend reads `~$…`. An `ON_ONLINE`
    /// column (the machine's hook: running, ok, failed (exit N), interrupted) appears only once
    /// some machine has one, so the table of a setup without hooks is unchanged.
    static func table(_ machines: [WireInfraMachine]) -> String {
        guard !machines.isEmpty else { return "no cloud machines" }
        let hooks = machines.contains { $0.onOnline != nil }
        // Likewise SEED, once some machine has a `seed`: how its repo store was seeded.
        let seeds = machines.contains { $0.seed != nil }
        var rows = [["NAME", "CLOUD", "TYPE", "STATE", "NET", "$/H", "SPENT", "TTL"] + (hooks ? ["ON_ONLINE"] : [])
                    + (seeds ? ["SEED"] : [])]
        for m in machines {
            // "reclaiming" in place of a live state while the cloud's notice stands: the one
            // thing about the machine a reader must act on.
            let state = m.interruption != nil && ["ready", "idle"].contains(m.state) ? "reclaiming" : m.state
            rows.append([m.name, m.cloud, m.instanceType.isEmpty ? "module" : m.instanceType, state, m.network,
                         m.hourlyUsd.map(usd) ?? "?", "~" + usd(m.spentUsd), span(m.ttlRemaining)]
                        + (hooks ? [m.onOnline ?? "-"] : []) + (seeds ? [m.seed ?? "-"] : []))
        }
        let hourly = machines.compactMap(\.hourlyUsd).reduce(0, +)
        rows.append(["TOTAL", "", "", "", "", usd(hourly), "~" + usd(machines.map(\.spentUsd).reduce(0, +)), ""]
                    + (hooks ? [""] : []) + (seeds ? [""] : []))
        return CLIOutput.columns(rows)
    }

    /// `ls --orphans`' section. "none" only when every account was read: an account that could
    /// not be scanned is said so, by name and why, never folded into an empty list.
    static func orphans(_ orphans: [String], unreadable: [String: String]) -> String {
        var lines: [String] = []
        if !orphans.isEmpty {
            lines.append("orphans (flightdeck infra down --orphan KIND:ID deletes one):")
            lines += orphans.map { "  \($0)" }
        } else if unreadable.isEmpty {
            lines.append("orphans: none")
        }
        for (cloud, why) in unreadable.sorted(by: { $0.key < $1.key }) {
            lines.append("could not scan \(cloud): \(why)")
        }
        return lines.joined(separator: "\n")
    }

    static func doctor(_ checks: [WireInfraCheck]) -> String {
        checks.flatMap { check in
            ["\(check.ok ? "✓" : "✗") \(check.name) — \(check.detail)"] + (check.fix.map { ["  fix: \($0)"] } ?? [])
        }.joined(separator: "\n")
    }

    static func usd(_ value: Double) -> String { String(format: "$%.2f", value) }

    /// Whole minutes, as `InfraService.span` writes them in the cost line: `2h48m`, `0m`.
    static func span(_ seconds: Int) -> String {
        let whole = max(0, seconds) / 60 * 60
        return whole == 0 ? "0m" : HostKit.Duration(seconds: whole).formatted
    }
}
