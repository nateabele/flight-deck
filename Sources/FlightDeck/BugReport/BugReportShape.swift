import Foundation

/// The part of a known JSON file that may go into a bug report, named field by field.
///
/// An allow-list, so that a field the app starts writing tomorrow stays out of every report until
/// someone adds it here. The other way round, each new field is a leak until someone notices.
indirect enum BugReportShape: Sendable {
    /// An id, a number, a date, a state: kept. A string too long to be one is replaced by its length.
    case value
    /// Words the app or a tool wrote (an error, a reason): kept, cut at the limit.
    case text(Int)
    /// Words a person or a model wrote. Kept only for the planning request the report is about;
    /// anywhere else their length is what is left.
    case words
    case list(BugReportShape)
    /// Keys are data (ids), every value has one shape.
    case map(BugReportShape)
    case fields([String: BugReportShape])

    static let text = BugReportShape.text(4000)

    /// Nil when there is nothing of that shape there.
    func cut(_ value: Any?, words keep: Bool) -> Any? {
        guard let value, !(value is NSNull) else { return nil }
        switch self {
        case .value:
            if let string = value as? String { return string.count > 300 ? Self.length(string) : string }
            return value is NSNumber ? value : nil
        case .text(let limit):
            guard let string = value as? String else { return value is NSNumber ? value : nil }
            return Self.clipped(string, limit)
        case .words:
            if let string = value as? String { return keep ? Self.clipped(string, 20_000) : Self.length(string) }
            if let list = value as? [Any] { return list.compactMap { cut($0, words: keep) } }
            return nil
        case .list(let shape):
            return (value as? [Any])?.compactMap { shape.cut($0, words: keep) }
        case .map(let shape):
            return (value as? [String: Any])?.compactMapValues { shape.cut($0, words: keep) }
        case .fields(let fields):
            guard let object = value as? [String: Any] else { return nil }
            var out: [String: Any] = [:]
            for (name, shape) in fields { out[name] = shape.cut(object[name], words: keep) }
            return out
        }
    }

    static func length(_ string: String) -> String { "<\(string.count) characters>" }
    static func clipped(_ string: String, _ limit: Int) -> String {
        string.count <= limit ? string : string.prefix(limit) + " <\(string.count - limit) more characters>"
    }
}

/// The files whose shape is known. A field missing from here was left out on purpose or is newer
/// than this list; either way the report goes without it.
extension BugReportShape {
    static func values(_ names: String...) -> [String: BugReportShape] { Dictionary(uniqueKeysWithValues: names.map { ($0, .value) }) }
    static func all(_ parts: [String: BugReportShape]...) -> BugReportShape { .fields(parts.reduce(into: [:]) { $0.merge($1) { $1 } }) }

    static let apiError = all(values("status", "kind", "isTransient", "retryAttempt", "nextRetryAt"))

    static let savedTabs = all(values("sessionCounter", "selectedSessionID"), [
        "owner": all(values("pid", "procStart")),
        "terminalSize": all(values("width", "height")),
        "processes": .map(all(["identity": all(values("pid", "procStart"))])),
        "projects": .list(all(values("path", "isCollapsed"))),
        "sessions": .list(all(
            values("id", "agent", "accountID", "activity", "intake", "swarmAgent", "unread", "hasBackgroundWork", "pinnedConversationID",
                   "workingDirectory", "transcriptDirectory", "flywheelAgentName"),
            ["title": .words, "apiError": apiError, "launchOverrides": all(values("model"), ["knobs": .map(.value)])])),
    ])

    /// Not the account's `label`: the user wrote it, and it may name a company. The redactor turns
    /// the `id` into `account-1`.
    static let lease = all(values("id", "pool"), ["account": all(values("id", "harness"))])
    static let swarm = all(
        values("id", "project", "cap", "autoCap", "state", "stopCause", "createdAt"),
        ["poolCaps": .map(.value), "spawnFailures": .map(.value), "ranking": .list(.value),
         "lane": all(values("main")),
         "filter": all(values("intake", "allReady"), ["tasks": .list(.value)]),
         // The reason a person reads on the card, written by the app or by `br`.
         "banner": .text,
         "waiting": .list(all(values("task"), ["reason": .text])),
         "unroutable": .list(all(values("task"), ["reason": .text])),
         "claimFailures": .map(all(values("revision", "wait", "until"), ["reason": .text])),
         "returns": .map(all(values("count", "revision"))),
         "launchRetry": all(values("config", "pauses", "at")),
         // Titles of tasks.
         "waitingOn": .words,
         "agents": .list(all(
            values("session", "agentName", "config", "task", "state", "stateSince", "pendingClaim", "excludedFromReuse", "neverPrompted", "marker",
                   "lastTask", "handedOffFrom", "handedOffTo", "turnSeen", "waitsOnPerson", "freshSince", "noticeTries", "noticeConversation"),
            ["lease": lease]))])

    static let agentLeases = BugReportShape.map(all(values("alerted"), [
        "stall": all(values("alerts"), ["why": .text]),
        "state": all(values("task", "silent", "noOutput", "dialog", "gone", "nudges", "nudged", "sinceNudge", "failing", "errorFree", "transcriptAt")),
    ]))
    static let reconciler = all(["unstaffedSince": .map(.value), "waitingSince": .map(.value), "systemPausedSince": .map(.value), "orphanSince": .map(.value)])

    static let lostMessage = all(values("outcome", "receivedAt", "agentSession", "project"), [
        "detail": .text,
        "report": all(values("stage", "session", "messageToken", "textLength", "activity", "appBuild", "connection", "acceptedAt", "deliveredAt", "detectedAt", "sentAt")),
    ])

    static let machine = all(
        values("cloud", "region", "instanceType", "state", "network", "createdAt", "deadline", "machineDeadline", "enrollingSince", "destroyAttempts",
               "lastDestroyAt", "session", "slot", "hourlyUSD"), ["failure": .text])
    static let delegatedRun = all(values("id", "kind", "state", "status", "startedAt", "endedAt", "owner", "applyMode"))

    // MARK: The planning request the report is about

    static let modelChoice = all(values("harness", "model", "effort"))
    static let op = all(
        values("op", "tempId", "id", "kind", "taskKind", "type", "priority", "estimateMinutes", "from", "to"),
        ["labels": .list(.value), "title": .words, "description": .words, "acceptance": .words,
         "need": all(values("kind"), ["evidence": .words, "source": .words, "any_of": .list(all(["label": .words])), "probe": all(values("timeout_s"), ["command": .words])])])
    static let seatConfig = all(values("persona", "effort", "harness", "model"), ["choice": modelChoice, "fallback": modelChoice])
    static let intake = all(
        values("id", "projectPath", "createdAt", "state", "recommended", "chosenPreset", "estimateBasis", "lastReestimatedWave"),
        ["title": .words, "intent": .words, "recommendationReason": .words, "failure": .text(20_000), "rawFailureOutput": .text(20_000),
         "triage": all(values("harness", "sessionID", "model", "effort")),
         "exchanges": .list(all(["questions": .words, "answers": .words, "structured": .list(all(values("id", "kind"), ["text": .words])),
                                 "structuredAnswers": .list(all(values("questionID"), ["selected": .list(.value), "other": .words]))])),
         "roundConfig": all(
            values("customized", "defaultPlay", "crossCheck", "freshEyesAndDedup", "polishCap", "refinementCap"),
            ["drafters": .list(seatConfig), "reviewers": .list(seatConfig), "integrators": .list(seatConfig), "polishers": .list(seatConfig),
             "synthesizer": seatConfig, "reviewer": seatConfig, "crossReviewer": seatConfig, "integrator": seatConfig, "polisher": seatConfig, "encoder": seatConfig]),
         "changeSet": all(values("graphObservedAt"), ["ops": .list(op)]),
         "reviewPatch": all(["remove": .list(.value), "replace": .list(all(values("index"))), "add": .list(all(values("op", "tempId")))]),
         "release": all(values("releasedAt", "appliedSteps"), ["idMap": .map(.value), "error": .text(20_000), "warnings": .list(.text), "untold": .list(.value)]),
         "swarmIDs": .list(.value), "reestimatedWaves": .list(.value)])

    static let diagnosis = all(values("category"), ["action": .text, "detail": .text(20_000)])
    static let tape = all(
        values("target", "status", "ackedCommandSeq", "extraRefinement", "extraPolish", "runnerPID", "heartbeat", "roundStartedAt", "failedAt"),
        ["pauseDiagnosis": diagnosis, "roundInProgress": all(values("stage", "round")),
         "checkpoints": .list(all(
            values("id", "parent", "stage", "round", "major", "createdAt", "startedAt"),
            ["record": all(
                values("changeCount", "linesAdded", "linesRemoved", "editConflict", "edgesChanged"),
                ["note": .words, "tally": all(values("agree", "disagree", "somewhat")),
                 "slots": .list(all(values("role", "persona", "status", "sessionID"), ["requested": modelChoice, "used": modelChoice, "diagnosis": diagnosis]))])]))])

    static let seatRun = all(values("pid", "sessionID", "started", "finished", "exitCode", "confinement"), ["confinementNote": .text])
    static let seatActivity = all(
        values("harness", "startedAt", "lastEventAt", "finished", "actionCount", "inputTokens", "outputTokens", "costUSD", "rateLimitedAt",
               "rateLimitStatus", "rateLimitResetsAt", "account", "accountID", "conversationID"),
        ["error": .text, "rateLimitWindows": .list(all(values("name", "utilization", "resetsAt")))])
    /// The end of an agent's output says why a run ended; everything before it is the user's code.
    static let seatEvent = all(values("type", "subtype", "is_error", "duration_ms", "num_turns", "stop_reason", "exit_code"),
                               ["result": .text(2000), "error": .text(2000)])
    static let seatAccounts = all(["agents": .map(all(values("accountID"), ["lease": lease]))])
    static let calibration = all(values("agentWallTimeCount", "legacyRatio", "machineWide", "medianMinutes", "ratio", "sampleCount"), ["medianByKind": .map(.value)])
    static let estimate = all(values("at", "task", "from", "to", "basis", "source"))
    static let command = all(values("seq", "at"), ["command": all(values("kind"))])

    // MARK: Crashes

    static let crash = all(
        values("procName", "captureTime", "procLaunch", "uptime", "modelCode", "cpuType", "faultingThread", "pid", "parentProc", "version"),
        ["exception": all(values("type", "signal", "codes", "subtype")),
         "termination": all(values("namespace", "code", "indicator", "flags"), ["reasons": .list(.text), "details": .list(.text)]),
         "osVersion": all(values("train", "build")), "asi": .map(.list(.text)), "bundleInfo": all(values("CFBundleShortVersionString", "CFBundleVersion")),
         "lastExceptionBacktrace": .list(frame), "threads": .list(all(values("id", "name", "queue", "triggered"), ["frames": .list(frame)])),
         "usedImages": .list(all(values("name", "uuid", "base", "size", "arch")))])
    static let frame = all(values("imageIndex", "imageOffset", "symbol", "symbolLocation", "sourceLine"))
}
