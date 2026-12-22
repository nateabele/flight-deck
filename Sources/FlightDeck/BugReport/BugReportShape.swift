import Foundation
import IntakeKit

/// What may be in each file of a report: the fields by name, and for each what kind of thing it
/// holds. `BugReportRedactor` cuts every file to its shape as the last step before it is written.
///
/// An allow-list, so that a field the app starts writing tomorrow stays out of every report until
/// someone adds it here. The other way round, each new field is a leak until someone notices. The
/// kind matters as much as the name: a field that should hold a state and holds a sentence instead
/// is not passed on as it is.
indirect enum BugReportShape: Sendable {
    case number
    /// A time, as a number or written out. Anything else is left out.
    case date
    /// An id the app gave. One it did not give is `id-3f9a2c`.
    case id
    /// Somebody's word used as an id (a planned task's short name): only what it ties together is kept.
    case reference
    /// One of a fixed set of words: a state, a kind, a model. Names are not looked for in it, so never
    /// for a word that a person or a model could have chosen.
    case code
    /// A path: its project, its depth and its ending.
    case place
    case task, host, account, pool
    /// What the app or a tool wrote, through the vocabulary, cut at the limit.
    case text(Int)
    /// The same where the app quotes a task's title: only how long that is.
    case quoting
    /// An agent by one of the app's names for them, or a kind of task the app starts every project with.
    /// Anyone else's word, a person's name among them, is `id-3f9a2c`.
    case agentName, kind
    /// What an agent or its program printed: the errors in it that are known beforehand, and its length.
    case error
    /// The name of a function in a crash, and a line of a report of a hang.
    case symbol, hang
    /// What a person or a model wrote, and the report is about: its secrets and names taken out, the
    /// words kept. Only for a planning request's notes and the report's own title and description.
    case prose(Int)
    /// What a person or a model wrote anywhere else: how long it is.
    case length
    /// How many there are.
    case count
    case list(BugReportShape)
    /// Keys are data too.
    case map(Key, BugReportShape)
    case fields([String: BugReportShape])

    enum Key: Sendable {
        case id, reference, code, task, pool, kind, words
        /// `<project>|<task>`.
        case placeAndTask
    }

    static let text = BugReportShape.text(4000)

    /// Nil when there is nothing of that shape there, and when time is up: the caller drops the file.
    func cut(_ value: Any?, by redactor: BugReportRedactor, isLate: @escaping @Sendable () -> Bool = { false }) -> Any? {
        guard let value, !(value is NSNull), !isLate() else { return nil }
        let string = value as? String
        switch self {
        case .number: return value is NSNumber ? value : nil
        case .date:
            guard let string else { return value is NSNumber ? value : nil }
            return string.range(of: #"^\d{4}-\d\d-\d\d[T ]\d\d:\d\d(:\d\d(\.\d{1,9})?)?( ?[+-]\d\d:?\d\d|Z)?$"#, options: .regularExpression) == nil ? nil : string
        case .length: return string.map { Self.isLength($0) ? $0 : Self.length($0) }
        case .count: return (value as? [Any])?.count ?? (value as? [String: Any])?.count ?? (value as? NSNumber)
        case .list(let shape): return (value as? [Any]).map { BugReportRedactor.joined($0).compactMap { shape.cut($0, by: redactor, isLate: isLate) } }
        case .map(let key, let shape):
            guard let object = value as? [String: Any] else { return nil }
            var out: [String: Any] = [:]
            for (name, value) in object.sorted(by: { $0.key < $1.key }) {
                guard let cut = shape.cut(value, by: redactor, isLate: isLate) else { continue }
                // Two names can end as one, and neither entry may hide the other.
                var shown = key.shown(name, redactor), copy = 2
                while out[shown] != nil { shown = "\(key.shown(name, redactor)) (\(copy))"; copy += 1 }
                out[shown] = cut
            }
            return out
        case .fields(let fields):
            guard let object = value as? [String: Any] else { return nil }
            return fields.reduce(into: [String: Any]()) { out, field in out[field.key] = field.value.cut(object[field.key], by: redactor, isLate: isLate) }
        default: break
        }
        guard let string else { return value is NSNumber ? value : nil }
        return switch self {
        case .id: redactor.id(string)
        case .reference: redactor.reference(string)
        case .code: redactor.code(string)
        case .place: redactor.place(string)
        case .task: redactor.task(string)
        case .host: redactor.host(string)
        case .account: redactor.account(string)
        case .pool: redactor.pool(string)
        case .text(let limit): redactor.line(string, limit: limit, isLate: isLate)
        case .quoting: redactor.quoting(string, isLate: isLate)
        case .agentName: AgentNames.isOne(string) ? string : redactor.reference(string)
        case .kind: Self.kinds.contains(string) ? string : redactor.reference(string)
        case .error: redactor.error(string, isLate: isLate)
        case .symbol: redactor.symbol(string)
        case .hang: redactor.hang(string)
        case .prose(let limit): Self.clipped(redactor.text(string), limit)
        default: nil
        }
    }

    fileprivate static let kinds = Set(SeedKinds.all(createdAt: .distantPast).map(\.id.rawValue))

    /// A file the person edited passes here a second time.
    static func length(_ text: String) -> String { "<\(text.count) characters>" }
    static func isLength(_ text: String) -> Bool { text.range(of: #"^<\d+ characters>$"#, options: .regularExpression) != nil }

    static func clipped(_ string: String, _ limit: Int) -> String {
        guard string.count > limit, string.range(of: #" <\d+ more characters>$"#, options: .regularExpression) == nil else { return string }
        return string.prefix(limit) + " <\(string.count - limit) more characters>"
    }
}

private extension BugReportShape.Key {
    func shown(_ name: String, _ redactor: BugReportRedactor) -> String {
        switch self {
        case .id: redactor.id(name)
        case .reference: redactor.reference(name)
        case .code: redactor.code(name)
        case .task: redactor.task(name)
        case .pool: redactor.pool(name)
        case .words: redactor.line(name, limit: 200)
        case .kind: BugReportShape.kinds.contains(name) ? name : redactor.reference(name)
        case .placeAndTask:
            name.lastIndex(of: "|").map { redactor.place(String(name[..<$0])) + "|" + redactor.task(String(name[name.index(after: $0)...])) } ?? redactor.reference(name)
        }
    }
}

/// The files, by their names in the bundle. A file or a field missing from here was left out on
/// purpose or is newer than this list; either way the report goes without it. `intake-plan.md` and
/// `transcript.jsonl` are prose and have no shape.
extension BugReportShape {
    private static func each(_ shape: BugReportShape, _ names: String...) -> [String: BugReportShape] { Dictionary(uniqueKeysWithValues: names.map { ($0, shape) }) }
    private static func all(_ parts: [String: BugReportShape]...) -> BugReportShape { .fields(parts.reduce(into: [:]) { $0.merge($1) { $1 } }) }

    static let files: [String: BugReportShape] = [
        "report.json": report, "live-state.json": liveState, "swarms.json": all(["swarms": .list(swarm)]), "swarm-log.jsonl": swarmLog,
        "task-leases.json": all(["leases": .map(.id, agentLease), "since": reconciler]), "saved-tabs.json": savedTabs, "lost-messages.jsonl": lostMessage,
        "hosts.json": all(["hosts": .list(pairedHost), "machines": .list(machine), "runs": .list(delegatedRun)]), "crashes.json": all(["reports": .list(crashReport)]),
        "app-log.jsonl": logLine, "intake.json": intake, "intake-rounds.json": tape, "intake-runs.json": seats, "intake-estimates.jsonl": estimate,
    ]

    static let report = all(
        each(.number, "v"), each(.date, "collectedAt"), each(.list(.text), "trimmed", "leftOut"), each(.code, "redaction"),
        ["app": all(each(.code, "version", "build", "macOS", "configuration", "model", "architecture"), each(.number, "processors", "memoryGB", "installed")),
         "draft": all(each(.id, "id", "tab", "intake"), each(.code, "kind", "area"), each(.prose(6000), "title", "description"), each(.number, "includesTranscript", "contactGiven")),
         "files": .list(all(each(.code, "name", "why"), each(.number, "bytes")))])

    static let logLine = all(each(.date, "t"), each(.code, "cat", "level"), each(.number, "pid", "installed"), each(.text, "process", "msg"))

    static let apiError = all(each(.number, "status", "isTransient", "retryAttempt"), each(.code, "kind"), each(.date, "nextRetryAt"))

    // MARK: What the app has in memory

    static let prompt = all(each(.id, "id"), each(.number, "characters", "voice"), each(.date, "queuedAt", "typedAt", "deadline"))
    static let liveState = all(
        each(.date, "takenAt", "runningSince"), each(.number, "displayCanDraw"),
        ["settings": all(each(.number, "retryAPIErrors", "resumeRunningSessions", "idleSleep", "confirmProjectClose", "customShell", "idleSleepSeconds", "confirmHandoffs", "handoffDeadlineSeconds"),
                         ["environmentNames": .list(.text)]),
         "projects": .list(all(each(.place, "project"), each(.number, "tabs", "flightControl", "collapsed", "isSubject", "isSymlink", "pathHasSpaces", "isOnThisDisk", "guided"), each(.code, "brief"))),
         "accounts": .list(all(each(.account, "id"), each(.code, "agent"), each(.number, "builtInHome", "removed", "signedInAsAnother"))),
         "tabs": .list(all(
            each(.id, "id", "intake", "conversation"), each(.place, "project"), each(.account, "account"), each(.date, "lastActiveAt"),
            each(.code, "agent", "activity", "agentActivity", "terminalAttached", "composer", "moving"), each(.text, "waitingFor", "agentProcessStart"),
            each(.number, "isSubject", "swarmAgent", "titleCharacters", "inWorktree", "answerless", "subagents", "backgroundWork", "unread", "selected", "hasSurface", "hasShellProcess",
                 "shellPID", "agentPID", "watchesStatus", "asleep", "retryAttempt", "renamePending", "agentAlive"),
            ["apiError": apiError, "prompt": all(each(.id, "call"), each(.code, "unreadable"), each(.number, "inSubagent", "dialogFromHook")),
             "queued": .list(prompt), "typed": .list(prompt), "deferred": prompt, "conversationOnDisk": all(each(.number, "exists", "bytes"), each(.date, "modified")),
             "lastRecords": .list(all(each(.date, "at"), each(.code, "type", "kind", "state")))])),
         "statusFiles": .list(all(each(.account, "account"), each(.id, "tab", "conversation"), each(.code, "activity"), each(.text, "waitingFor", "processStart", "pidStartedAt"),
                                  each(.date, "startedAt"), each(.number, "pid", "backgroundWork"))),
         "swarms": .list(all(each(.id, "id", "intake"), each(.place, "project"), each(.number, "freeSlots", "launchesAllowed", "isDriven"), each(.list(.task), "starting", "unsettledClaims"),
                             ["agents": .list(all(each(.id, "session"), each(.code, "health"), each(.number, "blockedCharacters", "need", "contested"), each(.date, "blockedAt")))])),
         "supervisor": all(each(.number, "passes", "firstPassDone"), ["refusals": .map(.id, .text)]),
         "intake": all(each(.id, "id"), each(.code, "state", "waitingToStart", "haltAsked"), each(.date, "waitingSince", "runnerHeartbeat", "unstaffedSince"), each(.text, "pause"),
                       each(.number, "editConflicts", "runnable", "graphRead"), each(.list(.task), "blockedTasks", "waitingTasks", "needTasks", "stalled", "active", "startingTasks"),
                       ["runningSeats": .list(.code), "tasks": .list(all(each(.task, "id"), each(.code, "status"), each(.agentName, "assignee"), each(.text, "why"), each(.list(.task), "waitsOn"), each(.date, "updatedAt"), each(.count, "labels")))]),
         "hosts": .list(all(each(.host, "host"), each(.code, "platform", "state"), each(.text, "reason"), each(.number, "beingReclaimed"))),
         "phone": all(each(.number, "attached", "paired", "listening")),
         "commandsRunning": .list(all(each(.text, "name"), each(.number, "pid", "seconds")))])

    // MARK: Tabs and tasks

    static let savedTabs = all(each(.number, "sessionCounter"), each(.id, "selectedSessionID"), [
        "owner": all(each(.number, "pid", "procStart")),
        "terminalSize": all(each(.number, "width", "height")),
        "processes": .map(.id, all(["identity": all(each(.number, "pid", "procStart"))])),
        "projects": .list(all(each(.place, "path"), each(.number, "isCollapsed"))),
        "sessions": .list(all(
            each(.id, "id", "intake", "pinnedConversationID"), each(.account, "accountID"), each(.code, "agent", "activity"), each(.number, "swarmAgent", "unread", "hasBackgroundWork"),
            each(.place, "workingDirectory", "transcriptDirectory"), each(.agentName, "flywheelAgentName"), each(.length, "title", "ownTitle"),
            ["apiError": apiError, "launchOverrides": all(each(.code, "model"), ["knobs": .map(.code, .text)])])),
    ])

    static let lease = all(each(.id, "id"), each(.pool, "pool"), ["account": all(each(.account, "id"), each(.code, "harness"))])
    static let swarm = all(
        each(.id, "id"), each(.place, "project"), each(.number, "cap", "autoCap"), each(.code, "state", "stopCause"), each(.date, "createdAt"),
        ["poolCaps": .map(.pool, .number), "spawnFailures": .map(.words, .number), "ranking": .list(.task),
         "lane": all(each(.number, "main")),
         "filter": all(each(.id, "intake"), each(.number, "allReady"), ["tasks": .list(.task)]),
         // The reason a person reads on the card, written by the app or by `br`.
         "banner": .text,
         "waiting": .list(all(each(.task, "task"), ["reason": .text])),
         "unroutable": .list(all(each(.task, "task"), ["reason": .text])),
         "claimFailures": .map(.task, all(each(.number, "wait"), each(.text, "reason", "revision"), each(.date, "until"))),
         "returns": .map(.task, all(each(.number, "count"), each(.text, "revision"))),
         "launchRetry": all(each(.text, "config"), each(.number, "pauses"), each(.date, "at")),
         // Titles of tasks.
         "waitingOn": .list(.length),
         "agents": .list(all(
            each(.id, "session", "handedOffFrom", "handedOffTo", "noticeConversation"), each(.task, "task", "lastTask", "pendingClaim"), each(.code, "state"), each(.date, "stateSince", "freshSince"),
            each(.agentName, "agentName"), each(.text, "config", "marker"), each(.number, "excludedFromReuse", "neverPrompted", "turnSeen", "waitsOnPerson", "noticeTries"),
            ["lease": lease]))])
    /// `words` is a need, told in an agent's own words (`BugReportSources.swarmLog`).
    static let swarmLog = all(each(.date, "at"), each(.code, "kind", "outcome"), each(.task, "task"), each(.id, "session", "swarm"), each(.text, "detail"), each(.length, "words"))

    static let agentLease = all(each(.number, "alerted"), [
        "stall": all(each(.number, "alerts"), ["why": .text]),
        "state": all(each(.task, "task"), each(.number, "silent", "noOutput", "dialog", "gone", "nudges", "nudged", "sinceNudge", "failing", "errorFree", "transcriptAt")),
    ])
    static let reconciler = all(["unstaffedSince": .map(.id, .date), "waitingSince": .map(.id, .date), "systemPausedSince": .map(.id, .date), "orphanSince": .map(.placeAndTask, .date)])

    static let lostMessage = all(each(.code, "outcome"), each(.date, "receivedAt"), each(.id, "agentSession"), each(.place, "project"), [
        "detail": .text,
        "report": all(each(.code, "stage", "activity", "appBuild", "connection"), each(.id, "session", "messageToken"), each(.number, "textLength"), each(.text, "failureReason"),
                      each(.date, "acceptedAt", "deliveredAt", "detectedAt", "failedAt", "sentAt")),
    ])

    static let pairedHost = all(each(.host, "name"), each(.id, "slot"), each(.code, "platform"), each(.date, "pairedAt", "lastSeenAt"), each(.count, "endpoints"))
    static let machine = all(
        each(.host, "name"), each(.id, "session", "slot"), each(.code, "cloud", "region", "instanceType", "state", "network"), each(.number, "destroyAttempts", "hourlyUSD"),
        each(.date, "createdAt", "deadline", "machineDeadline", "enrollingSince", "lastDestroyAt"), ["failure": .text])
    static let delegatedRun = all(each(.host, "host"), each(.id, "id", "owner"), each(.code, "kind", "state", "applyMode"), each(.number, "status"), each(.date, "startedAt", "endedAt"))

    // MARK: The planning request the report is about

    static let modelChoice = all(each(.code, "harness", "model", "effort"))
    static let probe = all(each(.number, "timeout_s"), each(.length, "command"))
    /// `tempId` and the ends of an edge are words of the plan: what each edge joins is kept.
    static let op = all(
        each(.code, "op", "kind", "type"), each(.kind, "taskKind"), each(.reference, "tempId", "id", "from", "to"), each(.number, "priority", "estimateMinutes"),
        each(.length, "title", "description", "acceptance"), each(.count, "labels"),
        ["need": all(each(.code, "kind"), each(.length, "evidence"), ["source": .text, "any_of": .list(all(each(.length, "label"), ["probe": probe])), "probe": probe])])
    static let seatConfig = all(each(.code, "persona", "effort", "harness", "model"), ["choice": modelChoice, "fallback": modelChoice])
    static let releaseRecord = all(each(.date, "releasedAt"), each(.number, "appliedSteps"), ["idMap": .map(.reference, .task), "error": .error, "warnings": .list(.quoting), "untold": .list(.task)])
    static let intake = all(
        each(.id, "id"), each(.place, "projectPath"), each(.date, "createdAt"), each(.code, "state", "recommended", "chosenPreset", "estimateBasis"), each(.number, "lastReestimatedWave"),
        each(.length, "title", "intent", "recommendationReason"), each(.error, "failure", "rawFailureOutput"),
        ["triage": all(each(.id, "sessionID"), each(.code, "harness", "model", "effort")),
         "exchanges": .list(all(each(.list(.length), "questions", "answers"), ["structured": .list(all(each(.reference, "id"), each(.code, "kind"), each(.length, "text"), each(.count, "options"))),
                                 "structuredAnswers": .list(all(each(.reference, "questionID"), each(.count, "selected"), each(.length, "other")))])),
         "roundConfig": all(
            each(.number, "customized", "freshEyesAndDedup", "polishCap", "refinementCap"), each(.code, "defaultPlay", "crossCheck"), each(.list(seatConfig), "drafters", "reviewers", "integrators", "polishers"),
            each(seatConfig, "synthesizer", "reviewer", "crossReviewer", "integrator", "polisher", "encoder")),
         "changeSet": all(each(.date, "graphObservedAt"), ["ops": .list(op)]),
         "reviewPatch": all(["remove": .list(.number), "replace": .list(all(each(.number, "index"))), "add": .list(all(each(.code, "op"), each(.reference, "tempId")))]),
         "release": releaseRecord, "priorRelease": releaseRecord,
         "swarmIDs": .list(.id), "reestimatedWaves": .list(.number)])

    static let diagnosis = all(each(.code, "category"), ["action": .text, "detail": .error])
    static let tape = all(
        each(.code, "target", "status"), each(.number, "ackedCommandSeq", "extraRefinement", "extraPolish", "runnerPID"), each(.date, "heartbeat", "roundStartedAt", "failedAt"),
        ["pauseDiagnosis": diagnosis, "roundInProgress": all(each(.code, "stage"), each(.number, "round")),
         "checkpoints": .list(all(
            each(.number, "id", "parent", "round", "major"), each(.code, "stage"), each(.date, "createdAt", "startedAt"),
            ["record": all(
                each(.number, "changeCount", "linesAdded", "linesRemoved", "editConflict", "edgesChanged"),
                ["note": .prose(20_000), "tally": all(each(.number, "agree", "disagree", "somewhat")),
                 "slots": .list(all(each(.code, "role", "persona", "status"), each(.id, "sessionID"), ["requested": modelChoice, "used": modelChoice, "diagnosis": diagnosis]))])]))])

    static let seats = all([
        "runs": .list(all(each(.code, "name"), each(.number, "outputBytes", "resultBytes"), each(.error, "stderr"), [
            "run": all(each(.number, "pid", "exitCode"), each(.id, "sessionID"), each(.date, "started", "finished"), each(.code, "confinement"), each(.text, "confinementNote")),
            "activity": all(
                each(.code, "harness", "rateLimitStatus"), each(.date, "startedAt", "lastEventAt", "rateLimitedAt", "rateLimitResetsAt"), each(.account, "account", "accountID"), each(.id, "conversation", "conversationID"),
                each(.number, "finished", "actionCount", "inputTokens", "outputTokens", "costUSD"), ["error": .error, "rateLimitWindows": .list(all(each(.code, "name"), each(.number, "utilization"), each(.date, "resetsAt")))]),
            // The end of an agent's output says why a run ended; everything before it is the user's code.
            "lastEvents": .list(all(each(.code, "type", "subtype", "stop_reason"), each(.number, "is_error", "duration_ms", "num_turns", "exit_code"), each(.error, "result", "error"))),
         ])),
        "files": .map(.code, all(each(.number, "bytes"), each(.date, "modified"))),
        "accounts": all(["agents": .map(.code, all(each(.account, "accountID"), ["lease": lease]))]),
        "calibration": all(each(.number, "agentWallTimeCount", "legacyRatio", "machineWide", "medianMinutes", "ratio", "sampleCount"), ["medianByKind": .map(.kind, .number)]),
        "commands": .list(command), "threadCommands": .list(command),
    ])
    static let command = all(each(.number, "seq"), each(.date, "at"), ["command": all(each(.code, "kind"))])
    static let estimate = all(each(.date, "at"), each(.task, "task"), each(.number, "from", "to"), each(.code, "basis", "source"), each(.length, "reason"))

    // MARK: Crashes

    static let frame = all(each(.number, "imageIndex", "imageOffset", "symbolLocation", "sourceLine"), each(.symbol, "symbol"))
    static let crash = all(
        each(.code, "procName", "modelCode", "cpuType", "parentProc"), each(.date, "captureTime", "procLaunch"), each(.number, "uptime", "faultingThread", "pid", "version"),
        ["exception": all(each(.code, "type", "signal"), each(.text, "codes", "subtype")),
         "termination": all(each(.code, "namespace"), each(.number, "code", "flags"), each(.text, "indicator"), each(.list(.text), "reasons", "details")),
         "osVersion": all(each(.code, "train", "build")), "asi": .map(.words, .list(.text)), "bundleInfo": all(each(.code, "CFBundleShortVersionString", "CFBundleVersion")),
         "lastExceptionBacktrace": .list(frame), "threads": .list(all(each(.number, "id", "triggered"), each(.text, "name", "queue"), ["frames": .list(frame)])),
         // With the base and the uuid, the offsets above are enough to name any function.
         "usedImages": .list(all(each(.symbol, "name"), each(.code, "uuid", "arch"), each(.number, "base", "size")))])
    static let crashReport = all(
        each(.code, "process", "kind"), each(.date, "date"), ["text": .list(.hang), "crash": crash,
        "header": all(each(.code, "app_version", "build_version", "bug_type", "os_version"), each(.date, "timestamp"))])
}
