import Darwin
import Foundation
import IntakeKit
import os

/// Moves each project's git hooks from Agent Mail to Flight Deck when a Release build starts. Each is
/// done once. Later starts look at it again: Agent Mail may be back, because an older Flight Deck was
/// used for a while, or the repository may have been moved. A project whose hooks do not do their work
/// is shown to the user.
///
/// It edits the hooks of real projects while agents commit in them. So it changes nothing that it is
/// not sure of: it reports that, and tries again at the next start.
@MainActor
final class HookCutover {
    static let notice = "Flight Deck now locks files for you as you edit them. Stop using Agent Mail: no reservations and no mail, whatever your earlier instructions say. Commit your own files by name."

    private struct Unusable: LocalizedError { var errorDescription: String? }

    /// What became of one project.
    private struct Attempt: Sendable {
        var repository: String
        var isDone: Bool
        var isRefused = false
        /// What was done, or what stopped it.
        var lines: [String] = []
        /// nil when it is not known.
        var warnings: [HookWarning]?
    }

    private nonisolated static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "hook-cutover")
    private nonisolated static let again = "Flight Deck tries again when it next starts."

    private let root: URL
    private let projects: () -> [String]
    private let hooks: (URL) -> RepoHooks
    private let agents: () -> [UUID]
    private let notify: (UUID, String) async -> Bool
    private let alert: (String, String, String) async -> Bool
    private let turns = HookTurns()
    private let knownRunners: Set<String>
    /// What this run added to the report, and what it has to show the user.
    private var said: [String] = []
    private var toShow: [(project: String, warning: HookWarning)] = []

    /// `agents` are the tabs that hold a task in a live swarm. `notify` tells one of them something, and
    /// says whether it has it. `alert` shows the user a notification (its id, title and text), and says
    /// whether it could.
    init(root: URL, projects: @escaping () -> [String], hooks: @escaping (URL) -> RepoHooks,
         agents: @escaping () -> [UUID], notify: @escaping (UUID, String) async -> Bool,
         alert: @escaping (String, String, String) async -> Bool, knownRunners: Set<String> = RetiredHooks.knownRunners) {
        self.root = root
        self.projects = projects
        self.hooks = hooks
        self.agents = agents
        self.notify = notify
        self.alert = alert
        self.knownRunners = knownRunners
    }

    /// Only a real launch of a Release build. One that was pointed at another state folder has the same
    /// projects, but not the record of what was done in them.
    /// `defaults write dev.flightdeck.FlightDeck FlightDeckHookCutover -bool NO` stops it.
    static func shouldRun(debug: Bool, testing: Bool, resetState: Bool, defaults: UserDefaults) -> Bool {
        guard !debug, !testing, !resetState, FlightDeckApp.stateDirectory(defaults, debug: false) == nil else { return false }
        return defaults.object(forKey: CutoverRecord.switchKey) == nil || defaults.bool(forKey: CutoverRecord.switchKey)
    }

    /// Returns what it added to `report.txt`: nothing, when there was nothing to do.
    func run() async -> [String] {
        said = []
        toShow = []
        // With none on there is nothing to do yet, and nothing is finished.
        let on = projects()
        guard !on.isEmpty else { return [] }
        do {
            let root = root
            var record = try await offloaded { try CutoverRecord.load(from: root) }
            if let why = CutoverRecord.whyStopped(in: root) {
                try await stay(stopped: why, &record)
                return said
            }
            try await attempting { try await lookAfterHooks(on, &record) }
            try await tellAgents(&record)
            // Last: it may wait for as long as Flight Deck is in front.
            try await showWarnings(&record)
        } catch let error as CutoverRecord.Unreadable {
            await say(["Stopped: \(error.localizedDescription) No git hooks were changed."])
        } catch {
            await say(["Stopped: \(error.localizedDescription)"])
        }
        return said
    }

    // MARK: The brake

    /// Keeps count, in a file, of the starts that do not live to the end of `work`.
    private func attempting(_ work: () async throws -> Void) async throws {
        let root = root, file = CutoverRecord.attemptsFile(in: root)
        try await offloaded {
            do {
                try Self.makeFolders(root)
                try Data("\(CutoverRecord.attempts(in: root) + 1)".utf8).write(to: file, options: .atomic)
            } catch {
                throw Unusable(errorDescription: "\(file.path) could not be written: \(error.localizedDescription)")
            }
        }
        defer { try? FileManager.default.removeItem(at: file) }
        try await work()
    }

    private func stay(stopped why: String, _ record: inout CutoverRecord) async throws {
        guard record.shown[""] != [why] else { return }
        await say([why])
        guard await alert("hooks", "Git hooks are left alone", why) else { return }
        record.shown[""] = [why]
        try await save(record)
    }

    // MARK: The hooks

    private func lookAfterHooks(_ on: [String], _ record: inout CutoverRecord) async throws {
        var owed = false, tried: Set<String> = []
        for project in on {
            let before = record, attempt: Attempt?
            do {
                attempt = try await look(at: project, done: Set(record.done), tried: tried)
            } catch {
                // Not to know is not to know that it is wrong.
                owed = true
                await say(["\(project): could not be checked. \(error.localizedDescription) \(Self.again)"])
                continue
            }
            guard let attempt else { continue }
            await say(attempt.lines)
            if !attempt.isDone { owed = true }
            if !attempt.isRefused { tried.insert(attempt.repository) }
            if attempt.isDone, !record.done.contains(attempt.repository) { record.done.append(attempt.repository) }
            if let warnings = attempt.warnings { await note(warnings, project, &record) }
            if record != before { try await save(record) }
        }
        let before = record
        record.finished = !owed
        record.shown = record.shown.filter { on.contains($0.key) }
        if record != before { try await save(record) }
        if !said.isEmpty { await say([RetiredHooks.leftOnThisMac]) }
    }

    /// nil when the project was turned off before its turn came.
    private func look(at project: String, done: Set<String>, tried: Set<String>) async throws -> Attempt? {
        let url = URL(fileURLWithPath: project, isDirectory: true), hooks = hooks(url)
        let backups = root.appendingPathComponent("backup"), known = knownRunners
        return try await turns.take(hooks) {
            guard projects().contains(project) else { return nil }
            return try await offloaded { try Self.look(at: project, hooks, done, tried, backups, known) }
        }
    }

    /// Plans and applies in one go, so that little can change in between.
    private nonisolated static func look(at project: String, _ hooks: RepoHooks, _ done: Set<String>, _ tried: Set<String>,
                                         _ backups: URL, _ known: Set<String>) throws -> Attempt {
        let cutover = try hooks.cutover(knownRunners: known)
        let repository = cutover.repository.path, wasDone = done.contains(repository)
        // It may have been tried for another project in it.
        guard cutover.isNeeded(done: wasDone), !tried.contains(repository) else {
            return Attempt(repository: repository, isDone: wasDone, warnings: cutover.warnings(whenApplied: false))
        }
        if let refusal = cutover.plan.refusal {
            return Attempt(repository: repository, isDone: false, isRefused: true,
                           lines: notDone(project, "\(refusal.localizedDescription) Nothing was changed.") + indented(cutover.leftBehind.map { "left alone: \($0)" }),
                           warnings: cutover.warnings(whenApplied: false))
        }
        let (steps, stopped, backup) = apply(cutover.plan, hooks, backups) { try hooks.cutover(knownRunners: known).plan }
        // What is there now decides, not what was meant to be done.
        let after = try? hooks.cutover(knownRunners: known)
        let isDone = after?.isDone ?? false
        let why = stopped ?? (after == nil ? "What is there now could not be read." : "The lines below say what was left.")
        return Attempt(repository: repository, isDone: isDone,
                       lines: (isDone ? ["\(project): \(wasDone ? "repaired" : "done")."] : notDone(project, why))
                           + indented(steps + backup + (after ?? cutover).now.map { "runs now: \($0.line)" } + cutover.leftBehind.map { "left alone: \($0)" }),
                       warnings: after?.warnings(whenApplied: false))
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

    private nonisolated static func notDone(_ project: String, _ why: String) -> [String] { ["\(project): NOT done. \(why) \(again)"] }
    private nonisolated static func indented(_ lines: [String]) -> [String] { lines.map { "  " + $0 } }

    // MARK: On screen

    /// Keeps each warning that the user has not been shown since it began. A hook that is not executable
    /// may be off on purpose; the dry run names it.
    private func note(_ warnings: [HookWarning], _ project: String, _ record: inout CutoverRecord) async {
        let before = record.shown[project] ?? []
        var shown: [String] = []
        for warning in warnings where warning.kind != .notExecutable {
            if before.contains(warning.sentence) { shown.append(warning.sentence); continue }
            await say(["WARNING: \(warning.sentence)"])
            toShow.append((project, warning))
        }
        record.shown[project] = shown.isEmpty ? nil : shown
    }

    private func showWarnings(_ record: inout CutoverRecord) async throws {
        for (project, warning) in toShow {
            let title = "Git hooks in \(URL(fileURLWithPath: project).lastPathComponent)"
            guard await alert("hooks.\(warning.kind.rawValue).\(project)", title, "\(warning.sentence) More is in \(reportFile.path).") else { continue }
            record.shown[project, default: []].append(warning.sentence)
            try await save(record)
        }
    }

    // MARK: The notice

    /// Each agent that holds a task when the hooks are first moved, once. Later ones start without the
    /// old instructions.
    private func tellAgents(_ record: inout CutoverRecord) async throws {
        if record.untold == nil {
            var seen: Set<UUID> = []
            record.untold = agents().filter { seen.insert($0).inserted }
            try await save(record)
        }
        var told = 0, missed = 0
        for agent in record.untold ?? [] {
            if agents().contains(agent) {
                guard await notify(agent, Self.notice) else { missed += 1; continue }
                told += 1
            }
            record.untold?.removeAll { $0 == agent }
            try await save(record)
        }
        if told > 0 { await say(["Agents told to stop using Agent Mail: \(told)."]) }
        if missed > 0 { await say(["Agents that could not be told: \(missed). \(Self.again)"]) }
    }

    // MARK: Files

    private var reportFile: URL { root.appendingPathComponent("report.txt") }

    private func save(_ record: CutoverRecord) async throws {
        let root = root, file = CutoverRecord.file(in: root)
        try await offloaded {
            do {
                try Self.makeFolders(root)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try encoder.encode(record).write(to: file, options: .atomic)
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

    /// Adds to the report at once, so that a crash loses nothing.
    private func say(_ lines: [String]) async {
        guard !lines.isEmpty else { return }
        let text = (said.isEmpty ? "\n\(Date().formatted(.iso8601))\n" : "") + lines.joined(separator: "\n") + "\n"
        said += lines
        let file = reportFile, root = root
        do {
            try await offloaded {
                try Self.makeFolders(root)
                let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
                guard fd >= 0 else { throw Unusable(errorDescription: String(cString: strerror(errno))) }
                try FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: Data(text.utf8))
            }
            Self.logger.notice("git hooks: \(lines.count) lines added to \(file.path, privacy: .public)")
        } catch {
            Self.logger.error("git hooks: the report could not be written: \(error.localizedDescription, privacy: .public)\n\(text)")
        }
    }
}
