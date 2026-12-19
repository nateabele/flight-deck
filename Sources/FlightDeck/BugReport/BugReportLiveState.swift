import FleetKit
import Foundation
import GuideKit
import IntakeKit

/// What the main actor knows that no file says, taken in one go.
struct BugReportSnapshot: Sendable {
    struct Tab: Sendable {
        var id: UUID
        var transcript: String?
    }
    struct Pool: Sendable {
        var id, label: String
    }
    /// `live-state.json` so far. It names projects by path: the redactor is what knows the labels.
    var live = Data()
    /// Open projects, in sidebar order.
    var projects: [String] = []
    var subjectProject: String?
    /// The conversation of the tab the report is about.
    var transcript: URL?
    var hostNames: [String] = []
    var accounts: [BugReportRedactor.Account] = []
    /// Pools by id and by what the user calls them.
    var pools: [Pool] = []
    /// What is left to look up on disk, off the main actor.
    var tabs: [Tab] = []
}

/// The in-memory half of a report. Each field here answers a question a past bug turned on and no
/// file could (docs/ARCHITECTURE.md, "Bug reports", names the bugs). Text people wrote is
/// counted, never copied: this covers every tab, and the report is about one.
struct BugReportLiveState: Encodable, Sendable {
    struct Prompt: Encodable, Sendable { var id: UUID?; var characters: Int; var queuedAt: Date?; var typedAt: Date?; var deadline: Date?; var voice: Bool? }
    struct Open: Encodable, Sendable { var call: String?; var unreadable: String?; var inSubagent: Bool; var dialogFromHook: Bool }
    struct Tab: Encodable, Sendable {
        var id: UUID
        var isSubject: Bool
        var project, agent: String
        var account, intake: UUID?
        var swarmAgent: Bool
        var conversation: UUID
        var titleCharacters: Int
        var inWorktree: Bool
        // What the sidebar shows.
        var activity, agentActivity, waitingFor: String?
        var answerless: Bool
        var subagents: Int
        var backgroundWork, unread, selected: Bool
        var lastActiveAt: Date?
        var apiError: SessionAPIError?
        var prompt: Open?
        // Whether anything is behind the terminal.
        var hasSurface, hasShellProcess: Bool
        var shellPID: Int32?
        var agentPID: Int32?
        var agentProcessStart: String?
        var watchesStatus: Bool
        var composer: String
        var asleep: Bool
        var moving: String?
        var retryAttempt: Int?
        // What waits to be typed.
        var queued, typed: [Prompt]
        var deferred: Prompt?
        var renamePending: Bool
    }
    struct Account: Encodable, Sendable { var id: UUID; var agent: String; var builtInHome, removed, signedInAsAnother: Bool }
    /// A row of an agent's own status registry. Two can name one pid, and one can name a pid that
    /// another program has had since.
    struct StatusFile: Encodable, Sendable {
        var account: UUID?
        var pid: Int32
        var tab: UUID?
        var conversation: UUID
        var activity: String
        var waitingFor: String?
        var startedAt: Date
        var processStart: String
        var backgroundWork: Bool
    }
    struct Settings: Encodable, Sendable {
        var retryAPIErrors, resumeRunningSessions, idleSleep, confirmProjectClose, customShell: Bool
        var idleSleepSeconds: Int
        var confirmHandoffs: Bool?
        var handoffDeadlineSeconds: Int?
        var environmentNames: [String]
    }
    struct Project: Encodable, Sendable { var project: String; var tabs: Int; var flightControl, collapsed, isSubject, isSymlink, pathHasSpaces, isOnThisDisk, guided: Bool }
    struct Agent: Encodable, Sendable { var session: UUID; var health: String; var blockedCharacters: Int?; var blockedAt: Date?; var need: Bool; var contested: Bool }
    struct Swarm: Encodable, Sendable {
        var id: UUID
        var project: String
        var intake: UUID?
        var freeSlots, launchesAllowed: Int
        var starting, unsettledClaims: [String]
        var agents: [Agent]
        var isDriven: Bool
    }
    struct Supervisor: Encodable, Sendable { var passes: Int; var firstPassDone: Bool; var refusals: [String: String] }
    struct TaskState: Encodable, Sendable { var id, status: String; var assignee, why: String?; var waitsOn: [String]; var updatedAt: String?; var labels: [String] }
    struct Intake: Encodable, Sendable {
        var id: UUID
        var state: String
        var waitingToStart: String?
        var waitingSince: Date?
        var haltAsked: String?
        var editConflicts: Int
        var runnerHeartbeat: Date?
        var runningSeats: [String]
        var blockedTasks, waitingTasks, needTasks: [String]
        var pause: String?
        var stalled, active, startingTasks: [String]
        var runnable: Bool?
        var unstaffedSince: Date?
        var graphRead: Bool
        var tasks: [TaskState]
    }
    struct Host: Encodable, Sendable { var host: String; var platform: String?; var state: String; var reason: String?; var beingReclaimed: Bool }
    struct Phone: Encodable, Sendable { var attached, paired: Int; var listening: Bool }

    var takenAt: Date
    var runningSince: Date?
    var displayCanDraw: Bool
    var settings: Settings
    var projects: [Project]
    var accounts: [Account]
    var tabs: [Tab]
    var statusFiles: [StatusFile]
    var swarms: [Swarm]
    var supervisor: Supervisor?
    var intake: Intake?
    var hosts: [Host]
    var phone: Phone?
}

extension BugReportSnapshot {
    @MainActor
    static func take(_ draft: BugReportDraft, store: SessionStore, fleet: FleetService?) -> BugReportSnapshot {
        typealias Live = BugReportLiveState
        let sessions = store.repos.flatMap(\.sessions)
        let wanted = draft.intake?.lowercased()
        let intake = wanted.flatMap { id in store.intakeService.intakes.first { $0.id.uuidString.lowercased() == id || (id.count >= 4 && $0.id.uuidString.lowercased().hasPrefix(id)) } }
        let subjectTab = draft.session.flatMap(store.session(for:))
        let subjectProject = intake?.projectPath ?? store.repos.first { $0.sessions.contains { $0.id == draft.session } }?.url.path

        let tabs = store.repos.flatMap { repo in repo.sessions.map { tab(store.reportFacts($0), $0, repo, store, isSubject: $0.id == draft.session) } }
        let rows = store.reportRegistryRows.map { account, row in
            Live.StatusFile(account: account, pid: row.pid, tab: sessions.first { $0.pinnedConversationID == row.sessionID }?.id, conversation: row.sessionID,
                            activity: row.activity.rawValue, waitingFor: row.waitingFor, startedAt: Date(timeIntervalSince1970: row.startedAt / 1000),
                            processStart: row.procStart, backgroundWork: row.reportsBackgroundWork)
        }
        let hosts = fleet?.hosts
        let state = Live(
            takenAt: Date(), runningSince: ProcessTree().startTime(of: getpid()).map { Date(timeIntervalSince1970: Double($0) / 1_000_000) },
            displayCanDraw: store.display.isDrawable, settings: settings(store.preferences),
            projects: store.repos.map { project($0, store, isSubject: $0.url.path == subjectProject) },
            accounts: (store.preferences?.preferences.accounts ?? []).map { account in
                Live.Account(id: account.id, agent: account.agent.rawValue,
                             builtInHome: account.home.deletingLastPathComponent().path == NSHomeDirectory() && account.home.lastPathComponent == ".\(account.agent.rawValue)",
                             removed: account.removedAt != nil,
                             signedInAsAnother: account.pinnedIdentity?.loginKey != nil && account.cachedIdentity?.loginKey != nil
                                && account.pinnedIdentity?.loginKey != account.cachedIdentity?.loginKey)
            },
            tabs: tabs, statusFiles: rows, swarms: swarms(store), supervisor: store.swarmReconcilerIfStarted.map {
                Live.Supervisor(passes: $0.passCount, firstPassDone: $0.firstPassDone, refusals: Dictionary(uniqueKeysWithValues: $0.refusals.map { ($0.key.uuidString, $0.value) }))
            },
            intake: intake.map { self.intake($0, store) },
            hosts: (hosts?.registry.hosts ?? []).map { host($0, hosts?.statuses[$0.slot], reclaimed: hosts?.interruptions[$0.slot] != nil) },
            phone: fleet.map { Live.Phone(attached: $0.attachedSlots.count, paired: store.preferences?.preferences.pairedDevices?.filter { !$0.isProvisional }.count ?? 0, listening: $0.boundPort != nil) })

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return BugReportSnapshot(
            live: (try? encoder.encode(state)) ?? Data(), projects: store.repos.map(\.url.path), subjectProject: subjectProject,
            transcript: subjectTab.flatMap { transcript($0, store) },
            hostNames: (hosts?.registry.hosts ?? []).map(\.name) + (fleet?.infra?.registry.machines ?? []).map(\.name),
            accounts: accounts(store.preferences?.preferences.accounts ?? []),
            pools: (store.preferences?.effectivePools ?? []).map { Pool(id: $0.id.rawValue, label: $0.label) },
            tabs: sessions.map { Tab(id: $0.id, transcript: transcript($0, store)?.path) })
    }

    /// Numbered in the order Settings lists them, removed ones too: a tab can still name one.
    static func accounts(_ accounts: [AgentAccount]) -> [BugReportRedactor.Account] {
        accounts.enumerated().map { index, account in
            let identities = [account.pinnedIdentity, account.cachedIdentity, account.observedIdentity]
            // The address too, whose first half is often a person.
            let names = Set(([account.displayName] + identities.flatMap { [$0?.organization, $0?.email] })
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            return .init(id: account.id.uuidString, label: "account-\(index + 1)", names: names.sorted())
        }
    }

    @MainActor private static func transcript(_ session: Session, _ store: SessionStore) -> URL? {
        if let watched = store.watchedTranscriptURL(of: session.id) { return watched }
        if let path = session.transcriptPath { return URL(fileURLWithPath: path) }
        return session.agent == .claude ? store.expectedTranscriptURL(for: session, cwd: session.transcriptDirectory) : nil
    }

    @MainActor private static func tab(_ facts: SessionStore.ReportFacts, _ session: Session, _ repo: Repo, _ store: SessionStore, isSubject: Bool) -> BugReportLiveState.Tab {
        let id = session.id, status = store.status(for: id)
        let call = store.openPromptCalls[id], unreadable = store.openPromptFailureCodes[id], dialog = store.pendingDialog(for: id) != nil
        let prompt = call != nil || unreadable != nil || dialog
            ? BugReportLiveState.Open(call: call, unreadable: unreadable, inSubagent: store.openPromptAgents[id] != nil, dialogFromHook: dialog) : nil
        return BugReportLiveState.Tab(
            id: id, isSubject: isSubject, project: repo.url.path, agent: session.agent.rawValue, account: session.accountID, intake: session.intake,
            swarmAgent: session.swarmAgent, conversation: session.pinnedConversationID, titleCharacters: session.title.count,
            inWorktree: session.transcriptDirectory != session.workingDirectory,
            activity: status?.activity.rawValue, agentActivity: status?.agentActivity.rawValue, waitingFor: status?.waitingFor, answerless: status?.answerless ?? false,
            subagents: status?.subagentCount ?? 0, backgroundWork: store.backgroundWorkSessions.contains(id), unread: store.unreadIdle.contains(id),
            selected: store.selectedSessionID == id, lastActiveAt: store.lastActiveAt(for: id), apiError: store.apiErrors[id], prompt: prompt,
            hasSurface: facts.hasSurface, hasShellProcess: store.processRegistry.all[id] != nil, shellPID: store.processRegistry.all[id]?.identity.pid,
            agentPID: facts.anchor?.pid, agentProcessStart: facts.anchor?.procStart, watchesStatus: facts.watchesStatus,
            composer: String(describing: facts.composer), asleep: store.sleepController.asleep.contains(id), moving: store.moving[id], retryAttempt: facts.retryAttempt,
            queued: (store.promptQueue[id] ?? []).map { .init(id: $0.token, characters: $0.text.count, queuedAt: $0.enqueuedAt, deadline: $0.deadline, voice: $0.voice) },
            typed: (store.typedPrompts[id] ?? []).map { .init(id: $0.prompt.token, characters: $0.prompt.text.count, queuedAt: $0.prompt.enqueuedAt, typedAt: $0.typedAt) },
            deferred: store.pendingPrompts[id].map { .init(characters: $0.text.count, deadline: $0.deadline) },
            renamePending: facts.renamePending)
    }

    @MainActor private static func settings(_ store: PreferencesStore?) -> BugReportLiveState.Settings {
        let shell = store?.preferences.shell
        return .init(
            retryAPIErrors: store?.autoRetriesAPIErrors ?? false, resumeRunningSessions: store?.preferences.claude?.autoResumeRunningSessions ?? false,
            idleSleep: store?.idleSleepEnabled ?? false, confirmProjectClose: store?.preferences.confirmations?.suppressProjectClose != true,
            customShell: shell?.shellOverride?.isEmpty == false, idleSleepSeconds: store?.sleepIdleThresholdSeconds ?? 0,
            confirmHandoffs: store?.capacity.confirmHandoffs, handoffDeadlineSeconds: store?.capacity.handoffDeadlineSeconds,
            environmentNames: (shell?.environment.keys).map { $0.sorted() } ?? [])
    }

    /// What a path is like, since what it is stays home: bugs have turned on a link and on a space.
    @MainActor private static func project(_ repo: Repo, _ store: SessionStore, isSubject: Bool) -> BugReportLiveState.Project {
        .init(project: repo.url.path, tabs: repo.sessions.count, flightControl: store.preferences?.projectSettings(repo.url.path).flywheelEnabled == true,
              collapsed: repo.isCollapsed, isSubject: isSubject, isSymlink: repo.url.resolvingSymlinksInPath().path != repo.url.standardizedFileURL.path,
              pathHasSpaces: repo.url.path.contains(" "), isOnThisDisk: !repo.url.path.hasPrefix("/Volumes/"),
              guided: store.preferences?.isGuided(project: repo.url.path) ?? false)
    }

    @MainActor private static func swarms(_ store: SessionStore) -> [BugReportLiveState.Swarm] {
        guard let service = store.swarmServiceIfBuilt else { return [] }
        return service.allRecords.map { record in
            let controller = service.controller(id: record.id)
            return .init(
                id: record.id, project: record.project, intake: record.intake, freeSlots: controller?.freeSlots ?? 0, launchesAllowed: controller?.launchesAllowed ?? 0,
                starting: controller?.inFlightTasks.sorted() ?? [], unsettledClaims: controller?.unsettledClaims.sorted() ?? [],
                agents: record.agents.filter { [.starting, .working, .idle].contains($0.state) }.map { agent in
                    let signals = service.signals[agent.session]
                    let health: String = switch service.leaseHealth?(agent.session) {
                    case .stalled(let why, _)?: "stalled: \(why)"
                    case .live?: "live"
                    case nil: "unknown"
                    }
                    return .init(session: agent.session, health: health, blockedCharacters: signals?.blocked?.count, blockedAt: signals?.blockedAt,
                                 need: signals?.need != nil, contested: service.isContested(agent.session))
                }, isDriven: controller != nil)
        }
    }

    @MainActor private static func intake(_ intake: Intake, _ store: SessionStore) -> BugReportLiveState.Intake {
        let service = store.intakeService, read = service.executionReads[intake.id], view = store.swarmReconcilerIfStarted?.view(intake: intake.id)
        let pending = service.pending[intake.id], graph = service.projectGraph(intake.projectPath)
        let ids = Set(intake.release.map { Array($0.idMap.values) } ?? [])
        let pause: String? = switch view?.pause {
        case .byHand?: "by hand"
        case .system(let banner, let since)?: "by itself since \(BugReportSources.stamp(since)): \(banner)"
        default: nil
        }
        var held: [String: [String]] = [:]
        if let graph { for edge in graph.edges { held[edge.dependent, default: []].append(edge.dependency) } }
        let tasks = ids.sorted().map { (id: String) -> BugReportLiveState.TaskState in
            let bead = graph?.beads[id]
            let status: String = bead?.status ?? read?.statuses?[id] ?? "unknown"
            let why: String? = (store.swarmReconcilerIfStarted?.why(task: id, project: intake.projectPath)).map(reason)
            return BugReportLiveState.TaskState(id: id, status: status, assignee: bead?.assignee, why: why, waitsOn: (held[id] ?? []).sorted(),
                                                updatedAt: bead?.updatedAt, labels: bead?.labels ?? [])
        }
        return .init(
            id: intake.id, state: intake.state.rawValue, waitingToStart: pending.map { $0.kind == .triage ? "triage" : "round" }, waitingSince: pending?.since,
            haltAsked: service.halts[intake.id].map { $0.kind == .pause ? "pause" : "stop" }, editConflicts: service.editConflicts[intake.id]?.count ?? 0,
            runnerHeartbeat: service.latestTapes[intake.id]?.heartbeat ?? service.tapes[intake.id]?.heartbeat,
            runningSeats: (service.seatActivities[intake.id] ?? [:]).filter { !$0.value.finished }.keys.sorted(),
            blockedTasks: read?.blocked.sorted() ?? [], waitingTasks: read?.waiting.sorted() ?? [], needTasks: read?.needTasks.sorted() ?? [],
            pause: pause, stalled: view?.stalled.sorted() ?? [], active: view?.active.sorted() ?? [], startingTasks: view?.starting.sorted() ?? [],
            runnable: view?.runnable, unstaffedSince: view?.unstaffedSince, graphRead: graph != nil,
            tasks: tasks)
    }

    /// `line` without the title of the task it waits on: the id says which one.
    static func reason(_ why: TaskWhy) -> String {
        switch why {
        case .waitingOnGate(let id, _): "waiting on gate \(id)"
        case .waitingOnTask(let id, _): "waiting on \(id) to close"
        default: why.line
        }
    }

    private static func host(_ record: HostRecord, _ state: HostLinkState?, reclaimed: Bool) -> BugReportLiveState.Host {
        let (word, reason): (String, String?) = switch state {
        case .connecting?: ("connecting", nil)
        case .online?: ("online", nil)
        case .offline?: ("offline", nil)
        case .refused(let why)?: ("refused", why)
        case .keyUnavailable(let why)?: ("key unavailable", why)
        case nil: ("not dialled", nil)
        }
        return .init(host: record.name, platform: record.platform, state: word, reason: reason, beingReclaimed: reclaimed)
    }
}

extension BugReportLiveState {
    /// The facts that take a system call per tab, added off the main actor: whether a terminal still
    /// has a client attached to its daemon, whether the conversation is on disk and moving, how
    /// a guided project's brief stands, when the process behind each pid really started, and which of the app's own commands hang.
    static func completed(_ snapshot: BugReportSnapshot) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: snapshot.live)) as? [String: Any] else { return snapshot.live }
        let daemons = PosixDaemonControl(), processes: ProcessInspecting = ProcessSnapshot.capture() ?? ProcessTree(), now = Date()
        func start(_ pid: Any?) -> String? {
            (pid as? Int).flatMap { processes.startTime(of: pid_t($0)) }.map { BugReportSources.stamp(Date(timeIntervalSince1970: Double($0) / 1_000_000)) }
        }
        let transcripts = Dictionary(snapshot.tabs.map { ($0.id.uuidString, $0.transcript) }) { first, _ in first }
        root["tabs"] = (root["tabs"] as? [[String: Any]] ?? []).map { tab in
            var tab = tab
            guard let id = tab["id"] as? String else { return tab }
            if let uuid = UUID(uuidString: id) {
                tab["terminalAttached"] = daemons.hasAttachedClient(uuid).map { $0 ? "yes" : "no" } ?? "no daemon"
            }
            if let path = transcripts[id] ?? nil {
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                tab["conversationOnDisk"] = ["exists": attributes != nil, "bytes": attributes?[.size] as? Int ?? 0,
                                             "modified": (attributes?[.modificationDate] as? Date).map(BugReportSources.stamp) ?? ""] as [String: Any]
                tab["lastRecords"] = lastRecords(URL(fileURLWithPath: path))
            }
            tab["agentAlive"] = (tab["agentPID"] as? Int).map { processes.startTime(of: pid_t($0)) != nil }
            return tab
        }
        // How a guided project's brief stands, in one word: the gates act only on a confirmed one. Looked
        // for as `GuideGate` does, and never what it says.
        root["projects"] = (root["projects"] as? [[String: Any]] ?? []).map { project in
            var project = project
            let folder = (project["project"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
            project["brief"] = project["guided"] as? Bool != true ? nil : folder.map { folder in
                GuideProject.locate(from: folder, ceiling: folder).map(Brief.state)?.label ?? "absent"
            }
            return project
        }
        root["statusFiles"] = (root["statusFiles"] as? [[String: Any]] ?? []).map { row in
            var row = row
            row["pidStartedAt"] = start(row["pid"]) ?? "no such process"
            return row
        }
        root["commandsRunning"] = processes.children(of: getpid()).sorted().compactMap { pid -> [String: Any]? in
            guard let started = processes.startTime(of: pid) else { return nil }
            return ["name": processes.comm(of: pid) ?? "", "pid": Int(pid), "seconds": Int(now.timeIntervalSince1970 - Double(started) / 1_000_000)]
        }
        return BugReportRedactor.encode(root, pretty: true)
    }
    /// The kind and the time of the last records in a tab's conversation, and nothing they say. A tab
    /// is "working" until its agent's last record says the turn is over, so which record that was, and
    /// when, tells an agent that is slow from one that stopped. Every agent keeps one record a line,
    /// each with its own names for the same three things.
    static func lastRecords(_ conversation: URL, count: Int = 20) -> [[String: Any]] {
        func records(_ limit: Int) -> [[String: Any]] { BugReportSources.read(conversation, in: nil, last: limit).map(BugReportSources.objects) ?? [] }
        var found = records(256_000)
        // One record can hold a whole file.
        if found.count < count { found = records(4_000_000) }
        return found.suffix(count).map { record in
            let payload = record["payload"] as? [String: Any], update = (record["params"] as? [String: Any])?["update"] as? [String: Any], message = record["message"] as? [String: Any]
            let parts = (message?["content"] as? [[String: Any]] ?? record["parts"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String }
            var out: [String: Any] = [:]
            out["type"] = record["type"] ?? record["method"]
            out["kind"] = payload?["type"] ?? update?["sessionUpdate"] ?? record["subtype"] ?? (parts.isEmpty ? nil : parts.suffix(6).joined(separator: " "))
            out["state"] = (payload?["item"] as? [String: Any])?["type"] ?? update?["status"] ?? record["status"] ?? message?["stop_reason"] ?? record["role"]
            // A number is seconds or, past the year 5000, milliseconds.
            let at = record["timestamp"] ?? record["created_at"] ?? record["completed"] ?? record["time"]
            out["at"] = (at as? NSNumber).map { BugReportSources.stamp(Date(timeIntervalSince1970: $0.doubleValue > 1e11 ? $0.doubleValue / 1000 : $0.doubleValue)) } ?? at as? String
            return out
        }
    }
}
