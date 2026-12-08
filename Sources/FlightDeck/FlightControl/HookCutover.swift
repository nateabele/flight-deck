import Darwin
import Foundation
import IntakeKit
import os

/// Moves each project's git hooks from Agent Mail to Flight Deck, once, when a Release build starts.
/// At each start after that, it repairs a project whose hooks git can no longer find.
///
/// It edits the hooks of real projects while agents commit in them. So it changes nothing that it is
/// not sure of: it reports that, and tries again at the next start.
@MainActor
final class HookCutover {
    /// The folder's name in the state folder.
    static let folder = "am-cutover"
    /// `defaults write dev.flightdeck.FlightDeck FlightDeckHookCutover -bool NO` stops it running.
    static let defaultsKey = "FlightDeckHookCutover"
    static let notice = "Flight Deck now locks files for you as you edit them. Stop using Agent Mail: no reservations and no mail, whatever your earlier instructions say. Commit your own files by name."

    /// `state.json`.
    struct State: Codable, Equatable {
        var v = 1
        /// The git folder of each repository that is done.
        var done: [String] = []
        var finished = false
        /// The projects to do: those that were on at the first run. One turned on later is Enable's.
        var projects: [String]?
        /// The agents that have not been told yet; nil before it is known who they are.
        var untold: [UUID]?
    }

    private struct Unusable: LocalizedError { var errorDescription: String? }

    /// What became of one project.
    private struct Attempt: Sendable {
        var repository: String
        var isDone: Bool
        var isRefused = false
        /// What was done, or what stopped it.
        var lines: [String] = []
    }

    private nonisolated static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "hook-cutover")

    private let root: URL
    private let projects: () -> [String]
    private let hooks: (URL) -> RepoHooks
    private let agents: () -> [UUID]
    private let notify: (UUID, String) async -> Bool
    private let turns = HookTurns()
    private let knownRunners: Set<String>

    /// `agents` are the tabs that hold a task in a live swarm. `notify` tells one of them something,
    /// and says whether it has it.
    init(root: URL, projects: @escaping () -> [String], hooks: @escaping (URL) -> RepoHooks,
         agents: @escaping () -> [UUID], notify: @escaping (UUID, String) async -> Bool,
         knownRunners: Set<String> = RetiredHooks.knownRunners) {
        self.root = root
        self.projects = projects
        self.hooks = hooks
        self.agents = agents
        self.notify = notify
        self.knownRunners = knownRunners
    }

    /// Only a real launch of a Release build. One that was pointed at another state folder has the same
    /// projects, but not the record of what was done in them.
    static func shouldRun(debug: Bool, testing: Bool, resetState: Bool, defaults: UserDefaults) -> Bool {
        guard !debug, !testing, !resetState, FlightDeckApp.stateDirectory(defaults, debug: false) == nil else { return false }
        return defaults.object(forKey: defaultsKey) == nil || defaults.bool(forKey: defaultsKey)
    }

    /// Returns what it added to `report.txt`: nothing, when there was nothing to do.
    func run() async -> [String] {
        var lines: [String] = []
        do {
            var state = try await load()
            let owed = try await moveHooks(&state, &lines)
            try await tellAgents(&state, &lines)
            await repair(except: owed, &lines)
        } catch {
            lines.append("Stopped: \(error.localizedDescription)")
        }
        await report(lines)
        return lines
    }

    // MARK: The move

    /// Gives the projects that are still to be done.
    private func moveHooks(_ state: inout State, _ lines: inout [String]) async throws -> Set<String> {
        if state.finished { return [] }
        if state.projects == nil {
            state.projects = projects()
            // Before anything is changed: it must be possible to keep a record of it.
            try await save(state)
        }
        var owed: Set<String> = [], tried: Set<String> = []
        for project in state.projects ?? [] where projects().contains(project) {
            do {
                guard let attempt = try await move(project, done: Set(state.done), tried: tried) else { continue }
                lines += attempt.lines
                if !attempt.isDone { owed.insert(project) }
                if !attempt.isRefused { tried.insert(attempt.repository) }
                if attempt.isDone, !state.done.contains(attempt.repository) {
                    state.done.append(attempt.repository)
                    try await save(state)
                }
            } catch let error as Unusable {
                throw error
            } catch {
                owed.insert(project)
                lines += Self.notDone(project, error.localizedDescription)
            }
        }
        if owed.isEmpty {
            state.finished = true
            try await save(state)
        }
        if !lines.isEmpty { lines.append(RetiredHooks.leftOnThisMac) }
        return owed
    }

    /// nil when the project was turned off before its turn came.
    private func move(_ project: String, done: Set<String>, tried: Set<String>) async throws -> Attempt? {
        let hooks = hooks(URL(fileURLWithPath: project, isDirectory: true))
        let backups = root.appendingPathComponent("backup"), known = knownRunners
        return try await turns.take(hooks) {
            guard projects().contains(project) else { return nil }
            return try await offloaded { try Self.move(project, hooks, done, tried, backups, known) }
        }
    }

    /// Plans and applies in one go, so that little can change in between.
    private nonisolated static func move(_ project: String, _ hooks: RepoHooks, _ done: Set<String>, _ tried: Set<String>,
                                         _ backups: URL, _ known: Set<String>) throws -> Attempt {
        guard let repository = try hooks.repository()?.path else { throw HookError.notARepository }
        // For another project in it.
        if done.contains(repository) || tried.contains(repository) { return Attempt(repository: repository, isDone: done.contains(repository)) }
        let cutover = try hooks.cutover(knownRunners: known)
        if let refusal = cutover.plan.refusal {
            return Attempt(repository: repository, isDone: false, isRefused: true,
                           lines: notDone(project, "\(refusal.localizedDescription) Nothing was changed.") + indented(cutover.leftBehind))
        }
        let (steps, stopped, backup) = apply(cutover.plan, hooks, backups) { try hooks.cutover(knownRunners: known).plan }
        // What is there now decides, not what was meant to be done.
        let after = try? hooks.cutover(knownRunners: known)
        let isDone = after?.isDone ?? false
        let why = stopped ?? (after == nil ? "What is there now could not be read." : "The lines below say what was left.")
        return Attempt(repository: repository, isDone: isDone,
                       lines: (isDone ? ["\(project): done."] : notDone(project, why))
                           + indented(steps + backup + (after ?? cutover).after.map { "runs now: \($0.line)" } + cutover.leftBehind.map { "left alone: \($0)" }))
    }

    /// Applies `plan`. Gives a line for each step that was done, why it stopped early if it did, and
    /// where the copies are.
    private nonisolated static func apply(_ plan: HookPlan, _ hooks: RepoHooks, _ backups: URL,
                                          again: () throws -> HookPlan) -> (steps: [String], stopped: String?, backup: [String]) {
        var n = 1
        while FileManager.default.fileExists(atPath: backups.appendingPathComponent("\(n)").path) { n += 1 }
        let backup = backups.appendingPathComponent("\(n)")
        var steps: [String] = [], stopped: String?
        do {
            steps = try hooks.apply(plan, backup: backup)
        } catch {
            stopped = error.localizedDescription
            // It does not say how far it came: what is not left to do was done.
            if let left = (try? again())?.lines { steps = plan.lines.filter { !left.contains($0) } }
        }
        let copied = FileManager.default.fileExists(atPath: backup.path)
        return (steps, stopped, copied ? ["copies of what was changed: \(backup.path)"] : [])
    }

    private nonisolated static func notDone(_ project: String, _ why: String) -> [String] {
        ["\(project): NOT done. \(why) Flight Deck tries again when it next starts."]
    }
    private nonisolated static func indented(_ lines: [String]) -> [String] { lines.map { "  " + $0 } }

    // MARK: The notice

    /// Each agent that holds a task when the hooks are first moved, once. Later ones start without the
    /// old instructions.
    private func tellAgents(_ state: inout State, _ lines: inout [String]) async throws {
        if state.untold == nil {
            var seen: Set<UUID> = []
            state.untold = agents().filter { seen.insert($0).inserted }
            try await save(state)
        }
        var told = 0, missed = 0
        for agent in state.untold ?? [] {
            if agents().contains(agent) {
                guard await notify(agent, Self.notice) else { missed += 1; continue }
                told += 1
            }
            state.untold?.removeAll { $0 == agent }
            try await save(state)
        }
        if told > 0 { lines.append("Agents told to stop using Agent Mail: \(told).") }
        if missed > 0 { lines.append("Agents that could not be told: \(missed). Flight Deck tries again when it next starts.") }
    }

    // MARK: The repair

    /// A repository that was moved or copied names a hooks folder that is not its own, so its hooks do
    /// not run.
    private func repair(except owed: Set<String>, _ lines: inout [String]) async {
        let backups = root.appendingPathComponent("backup")
        for project in projects() where !owed.contains(project) {
            let hooks = hooks(URL(fileURLWithPath: project, isDirectory: true))
            do {
                guard try await offloaded({ try hooks.hooksPathIsStale() }) else { continue }
                lines += try await turns.take(hooks) {
                    guard projects().contains(project) else { return [] }
                    return try await offloaded { try Self.repair(project, hooks, backups) }
                }
            } catch {
                lines.append("\(project): its git hooks could not be checked. \(error.localizedDescription)")
            }
        }
    }

    private nonisolated static func repair(_ project: String, _ hooks: RepoHooks, _ backups: URL) throws -> [String] {
        guard try hooks.hooksPathIsStale() else { return [] }
        func plan() throws -> HookPlan { HookPlan.make(try hooks.facts(), mode: .install) }
        let repair = try plan()
        func failed(_ why: String) -> String { "\(project): git does not run the hooks here, and Flight Deck could not repair that. \(why)" }
        if let refusal = repair.refusal { return [failed(refusal.localizedDescription)] }
        let (steps, stopped, backup) = apply(repair, hooks, backups, again: plan)
        let isStale = (try? hooks.hooksPathIsStale()) ?? true
        return [isStale ? failed(stopped ?? "") : "\(project): git did not run the hooks here. Repaired."] + indented(steps + backup)
    }

    // MARK: Files

    private var stateFile: URL { root.appendingPathComponent("state.json") }

    private func load() async throws -> State {
        let file = stateFile
        return try await offloaded {
            guard FileManager.default.fileExists(atPath: file.path) else { return State() }
            // Starting again from nothing would do projects that were turned on since.
            guard let state = try? JSONDecoder().decode(State.self, from: Data(contentsOf: file)), state.v == 1 else {
                throw Unusable(errorDescription: "\(file.path) cannot be read. No git hooks were changed.")
            }
            return state
        }
    }

    private func save(_ state: State) async throws {
        let file = stateFile, root = root
        try await offloaded {
            do {
                try Self.makeFolders(root)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try encoder.encode(state).write(to: file, options: .atomic)
            } catch {
                throw Unusable(errorDescription: "\(file.path) could not be written: \(error.localizedDescription)")
            }
        }
    }

    /// Only this user may look: a hook can hold a secret.
    private nonisolated static func makeFolders(_ root: URL) throws {
        for folder in [root, root.appendingPathComponent("backup")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
    }

    private func report(_ lines: [String]) async {
        guard !lines.isEmpty else { return }
        let file = root.appendingPathComponent("report.txt"), root = root
        let text = "\(Date().formatted(.iso8601))\n" + lines.joined(separator: "\n") + "\n\n"
        do {
            try await offloaded {
                try Self.makeFolders(root)
                let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
                guard fd >= 0 else { throw Unusable(errorDescription: String(cString: strerror(errno))) }
                try FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: Data(text.utf8))
            }
            Self.logger.notice("git hooks: \(lines.count) lines added to \(file.path, privacy: .public)")
        } catch {
            Self.logger.error("git hooks: no report could be written: \(error.localizedDescription, privacy: .public)\n\(text)")
        }
    }
}
