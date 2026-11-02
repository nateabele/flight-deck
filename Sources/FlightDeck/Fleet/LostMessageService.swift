import FleetKit
import Foundation
import IntakeKit
import OSLog

/// What this Mac decides to do about a phone's `client.lostMessage` report. Pure, so every
/// rule below is testable by moving a date.
///
/// **Three separate questions, answered in this order, and the order matters.** Is this a
/// report already acted on (`duplicate`)? Is there a Flight Deck project open to hand it to
/// (`noProject`)? Is the budget spent (`suppressed`)? Only a report that reaches `dispatch`
/// spends any budget: a report with nowhere to go, or one a cooldown already covers, must not
/// use up the three agents an hour that a different, real loss would need.
///
/// **The limits exist because the trigger is a phone.** A bug in the detector, or one stuck
/// session losing every message, would otherwise open an agent per report and spend real
/// tokens on a tab nobody asked for. At most one per (session, stage) per 30 minutes and
/// three an hour overall bound that to a cost a person can notice and stop.
struct LostMessageDispatchPolicy {
    struct Project: Equatable {
        let id: UUID
        let path: String
        /// Every `url =` under a `[remote …]` in the repo's git config.
        let remotes: [String]
    }

    enum Decision: Equatable {
        /// This report token was already handled; the phone is resending after a lost ack.
        case duplicate
        /// No open project is the Flight Deck repo. Logged, nothing launched.
        case noProject
        /// A limit applies. The string is the reason, for the log.
        case suppressed(String)
        case dispatch(project: Project, prompt: String)
    }

    static let sessionStageCooldown: TimeInterval = 30 * 60
    static let hourlyLimit = 3
    static let hourlyWindow: TimeInterval = 60 * 60

    /// A set that grows only by phone reports, so it is bounded by the phone's own queue cap
    /// (50) times however many resends: not a leak worth a second structure.
    private var seenTokens: Set<UUID> = []
    private var lastDispatch: [String: Date] = [:]
    private var dispatches: [Date] = []

    /// The matching rule: the directory is called `flight-deck`, or a git remote's URL contains
    /// `flight-deck`. Both, because the checkout's name is the user's choice (a worktree is
    /// named for its branch) and a remote is not.
    static func isFlightDeckRepo(path: String, remotes: [String]) -> Bool {
        if URL(fileURLWithPath: path).lastPathComponent == "flight-deck" { return true }
        return remotes.contains { $0.contains("flight-deck") }
    }

    mutating func decide(
        token: UUID, report: LostMessageReport, projects: [Project], now: Date
    ) -> Decision {
        guard seenTokens.insert(token).inserted else { return .duplicate }
        guard let project = projects.first(where: { Self.isFlightDeckRepo(path: $0.path, remotes: $0.remotes) })
        else { return .noProject }

        let key = "\(report.session.uuidString)/\(report.stage)"
        if let last = lastDispatch[key], now.timeIntervalSince(last) < Self.sessionStageCooldown {
            return .suppressed("an agent was already dispatched for this session and stage within 30 minutes")
        }
        dispatches.removeAll { now.timeIntervalSince($0) >= Self.hourlyWindow }
        if dispatches.count >= Self.hourlyLimit {
            return .suppressed("\(Self.hourlyLimit) agents were already dispatched in the last hour")
        }
        lastDispatch[key] = now
        dispatches.append(now)
        return .dispatch(project: project, prompt: Self.prompt(for: report))
    }

    /// The first message of the agent that investigates.
    ///
    /// The report goes in whole, as JSON, rather than summarised: the fields that matter (which
    /// stage, what the session was doing, which build) are the ones a summary would drop first,
    /// and the agent has no phone to ask. No control characters: `SessionStore.submitPrompt`
    /// refuses them, and a refused prompt is a tab opened for nothing.
    static func prompt(for report: LostMessageReport) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(report)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return """
        The Flight Deck phone app just lost a message it sent to Flight Deck. It noticed that no \
        confirmation arrived, or that the message was never typed into the agent, or never showed up in \
        the conversation, and reported it to this Mac. The report, verbatim:

        \(json)

        What the stages mean: noAck is a send the Mac never acknowledged. neverDelivered is acknowledged \
        but never typed into the agent (no promptTyped). neverApplied is typed but never seen in the \
        transcript. failed is a refusal from the Mac itself. The machinery is PromptOutbox and \
        LostMessageDetector in Sources/FleetKit, SessionTimelineModel.dispatch on the phone, and \
        FleetService and SessionStore.submitPrompt (with flushPromptQueue) on the Mac.

        Please investigate the root cause in Flight Deck and fix it. Reproduce it with a test first if you \
        can, make the fix, and commit it on a new branch (do not commit to master). If the message was \
        lost for an ordinary reason, such as the phone being offline, say so and change nothing.
        """
    }
}

/// Reads a repo's remotes without running `git`: a project open in the sidebar is a directory,
/// and spawning a process per project per report is a cost this check does not need.
enum GitRemotes {
    /// Every `url =` that sits under a `[remote "…"]` header.
    static func urls(inConfig config: String) -> [String] {
        var inRemote = false
        var urls: [String] = []
        for raw in config.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inRemote = line.hasPrefix("[remote ") }
            else if inRemote, line.hasPrefix("url"), let eq = line.firstIndex(of: "=") {
                urls.append(line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces))
            }
        }
        return urls
    }

    /// The remotes of the repo at `path`, following a worktree's `.git` file to the common
    /// directory that holds the real config. Empty when there is no repo.
    static func urls(inRepoAt path: String) -> [String] {
        let manager = FileManager.default
        let dotGit = URL(fileURLWithPath: path).appendingPathComponent(".git")
        var gitDir = dotGit
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return [] }
        if !isDirectory.boolValue {
            // A linked worktree: `.git` is a file reading `gitdir: <path>`.
            guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                  let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
            else { return [] }
            let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: path, isDirectory: true))
            // Its config lives in the main repo, which `commondir` names relative to this one.
            if let common = try? String(contentsOf: gitDir.appendingPathComponent("commondir"), encoding: .utf8) {
                gitDir = URL(fileURLWithPath: common.trimmingCharacters(in: .whitespacesAndNewlines),
                             relativeTo: gitDir)
            }
        }
        guard let config = try? String(contentsOf: gitDir.appendingPathComponent("config"), encoding: .utf8)
        else { return [] }
        return urls(inConfig: config)
    }
}

/// One line of `lost-messages.jsonl`: what arrived and what this Mac did about it.
struct LostMessageLogRecord: Codable, Equatable {
    var receivedAt: Date
    var token: UUID
    /// `dispatched`, `no-project`, `suppressed`, `dispatch-failed`.
    var outcome: String
    var detail: String?
    var project: String?
    /// The tab opened for the investigation.
    var agentSession: UUID?
    var report: LostMessageReport
}

/// The append-only record of every report, kept whether or not an agent was sent: a report
/// that went nowhere is still evidence that a message was lost.
///
/// Next to `sessions.json` (the `-FlightDeckStateDir` override, else
/// `FileSessionPersistence.defaultDirectory()`, which splits Debug from Release), as JSONL so a person can `jq` it and a failed write loses one line, not the
/// file. Every failure is swallowed, as `PromptLifecycleLog.write` does: a log that cannot be
/// written is no reason to refuse a phone's report.
@MainActor
struct LostMessageLog {
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "lost-message")

    let fileURL: URL

    /// `nil` is the app's state directory, resolved here rather than as a default argument:
    /// `stateDirectory()` is main-actor and a default argument is evaluated outside it.
    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? (FlightDeckApp.stateDirectory() ?? FileSessionPersistence.defaultDirectory())
            .appendingPathComponent("lost-messages.jsonl", isDirectory: false)
    }

    func append(_ record: LostMessageLogRecord) {
        // `notice`, not `info`: `info` is not persisted, see `PromptLifecycleLog.record`. The
        // preview is the user's own text and stays out of the unified log.
        Self.logger.notice("""
            lost message outcome=\(record.outcome, privacy: .public) \
            stage=\(record.report.stage, privacy: .public) \
            session=\(record.report.session.uuidString, privacy: .public) \
            token=\(record.token.uuidString, privacy: .public)
            """)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(record) else { return }
        let manager = FileManager.default
        if !manager.fileExists(atPath: fileURL.path) {
            try? manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            manager.createFile(atPath: fileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: data + Data("\n".utf8))
    }
}

/// Receives a phone's lost-message reports: logs each, and when a Flight Deck project is open,
/// opens an agent on it.
///
/// The launch and the delivery are closures so the contract is testable without a GUI;
/// `live(store:)` binds them to the store.
@MainActor
final class LostMessageService {
    struct Seams {
        /// The open projects, with their remotes.
        var projects: () -> [LostMessageDispatchPolicy.Project]
        /// Opens a claude tab in the directory without moving the desk's selection; nil if it
        /// could not.
        var launch: (String) async -> UUID?
        /// Types the prompt once the tab has a composer. False if it never did.
        var deliver: (String, UUID) async -> Bool
    }

    private var policy = LostMessageDispatchPolicy()
    private let log: LostMessageLog
    private let seams: Seams
    private let now: () -> Date

    init(log: LostMessageLog? = nil, seams: Seams, now: @escaping () -> Date = Date.init) {
        self.log = log ?? LostMessageLog()
        self.seams = seams
        self.now = now
    }

    /// Logs, decides and, if told to, dispatches. Returns the dispatch's task so a test can
    /// await it; production ignores it. A duplicate token is not logged again.
    @discardableResult
    func handle(token: UUID, report: LostMessageReport) -> Task<Void, Never>? {
        let received = now()
        func record(_ outcome: String, detail: String? = nil, project: String? = nil, tab: UUID? = nil) {
            log.append(LostMessageLogRecord(
                receivedAt: received, token: token, outcome: outcome, detail: detail,
                project: project, agentSession: tab, report: report))
        }
        switch policy.decide(token: token, report: report, projects: seams.projects(), now: received) {
        case .duplicate:
            return nil
        case .noProject:
            record("no-project")
            return nil
        case .suppressed(let reason):
            record("suppressed", detail: reason)
            return nil
        case .dispatch(let project, let prompt):
            return Task { @MainActor in
                guard let tab = await self.seams.launch(project.path) else {
                    record("dispatch-failed", detail: "could not open a session", project: project.path)
                    return
                }
                guard await self.seams.deliver(prompt, tab) else {
                    record("dispatch-failed", detail: "the session never took the prompt",
                           project: project.path, tab: tab)
                    return
                }
                record("dispatched", project: project.path, tab: tab)
            }
        }
    }

    /// Wired to the real store: projects from the sidebar, a claude tab from `createSession`,
    /// and the prompt through the same `PromptDelivery` the swarm uses, which waits for the new
    /// tab's composer instead of guessing when it is up.
    static func live(store: SessionStore, log: LostMessageLog? = nil) -> LostMessageService {
        let delivery = PromptDelivery(
            submit: { [weak store] text, token, id in store?.submitPrompt(text, token: token, to: id) ?? .unknownSession },
            pending: { [weak store] token, id in store?.isPromptQueued(token, for: id) ?? false },
            withdraw: { [weak store] token, id in store?.withdrawQueuedPrompt(token, from: id) },
            sleep: { try? await Task.sleep(for: $0) },
            now: Date.init, timeout: SwarmTiming.composerTimeout,
            exists: { [weak store] in store?.sessionExists($0) ?? false })
        return LostMessageService(log: log, seams: Seams(
            projects: { [weak store] in
                (store?.repos ?? []).map {
                    .init(id: $0.id, path: $0.url.path, remotes: GitRemotes.urls(inRepoAt: $0.url.path))
                }
            },
            launch: { [weak store] path in
                guard let store else { return nil }
                // The same display guard `FleetService.createSession` applies: a terminal built
                // with the display asleep is inert from birth.
                if !store.canCreateTerminal, !(await store.awaitTerminalCreatable()) { return nil }
                // `selecting: false`: an investigation the phone triggered must not move the
                // desk's selection off whatever the person is looking at.
                guard case .success(let id) = await store.createSession(agent: .claude, in: path, selecting: false),
                      store.sessionExists(id) else { return nil }
                return id
            },
            deliver: { text, tab in
                if case .success = await delivery.deliver(text, to: tab) { return true }
                return false
            }))
    }
}
