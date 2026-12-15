import Foundation

/// The estimator's turn after a wave finishes (spec §8.3–8.4): what it is told, the answer's
/// schema, and the check the answer must pass before any estimate is written.
public enum Reestimate {
    public struct Estimate: Codable, Equatable, Sendable {
        public var id: String
        public var minutes: Int
        public var reason: String
        public init(id: String, minutes: Int, reason: String) {
            self.id = id; self.minutes = minutes; self.reason = reason
        }
    }

    public struct Output: Codable, Equatable, Sendable {
        public var estimates: [Estimate]
        public init(estimates: [Estimate]) { self.estimates = estimates }
    }

    public static let schemaJSON = #"{"type":"object","additionalProperties":false,"required":["estimates"],"properties":{"estimates":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["id","minutes","reason"],"properties":{"id":{"type":"string"},"minutes":{"type":"integer"},"reason":{"type":"string"}}}}}}"#

    /// What the estimator is told about one task. `status` is a `TaskSet.Status` raw value.
    public struct TaskFacts: Equatable, Sendable {
        /// The bead id.
        public var id: String
        public var title: String
        public var description: String?
        public var acceptance: String?
        public var kind: String?
        /// 0-based, as `TaskSet.Node.wave`.
        public var wave: Int
        public var status: String
        public var original: Int?
        public var current: Int?
        public var history: [EstimateChange]
        /// Minutes from claim to close, for a closed task.
        public var actual: Double?
        public var estimateAtClaim: Int?
        public var closeReason: String?
        public var files: [String]
        /// Minutes so far, for a task in progress.
        public var elapsed: Double?
        public var holder: String?

        public init(id: String, title: String, description: String? = nil, acceptance: String? = nil,
                    kind: String? = nil, wave: Int, status: String, original: Int? = nil, current: Int? = nil,
                    history: [EstimateChange] = [], actual: Double? = nil, estimateAtClaim: Int? = nil,
                    closeReason: String? = nil, files: [String] = [], elapsed: Double? = nil, holder: String? = nil) {
            self.id = id; self.title = title; self.description = description; self.acceptance = acceptance
            self.kind = kind; self.wave = wave; self.status = status; self.original = original; self.current = current
            self.history = history; self.actual = actual; self.estimateAtClaim = estimateAtClaim
            self.closeReason = closeReason; self.files = files; self.elapsed = elapsed; self.holder = holder
        }

        /// Done or deferred: evidence for the estimator, not a task it re-estimates.
        public var isClosed: Bool {
            status == TaskSet.Status.done.rawValue || status == TaskSet.Status.deferred.rawValue
        }
    }

    /// This swarm's own running ratio: the median actual / estimate-at-claim over its closed
    /// tasks; nil with fewer than two.
    public static func swarmRatio(_ tasks: [TaskFacts]) -> Double? {
        let ratios = tasks.compactMap { task -> Double? in
            guard let actual = task.actual, let estimate = task.estimateAtClaim, estimate > 0 else { return nil }
            return actual / Double(estimate)
        }
        return ratios.count >= 2 ? Median.lower(ratios) : nil
    }

    /// `wave` is the 0-based wave that just finished.
    public static func prompt(plan: String, wave: Int, tasks: [TaskFacts],
                              calibration: EstimateCalibration?, swarmRatio: Double?) -> String {
        let range = ChangeSetValidator.estimateRange
        let anchor = Triage.estimateAnchor(calibration: calibration)
        var sections = [
            """
            A swarm of coding agents is working through this plan's tasks, and wave \(wave + 1) has \
            just finished. Re-estimate every task under "Tasks to re-estimate", using what the \
            finished tasks really took.

            An estimate is an agent wall-time ETA from task claim to task close: the minutes one \
            coding agent takes, running unattended, from claiming the task to closing it, tests and \
            verification included. It is not a person's time: count no human review, meetings or \
            calendar waiting. Measured anchor: \(anchor); a large UI or integration task can take \
            about an hour. Give whole minutes, \(range.lowerBound)–\(range.upperBound). A task you expect to take \
            more than about 120 minutes should have been split: still estimate it, and say so in the reason.
            - For a task in progress, give its total minutes from claim to close, not the minutes remaining.
            - Give a one-line reason for each estimate.
            - Keep an estimate (give it unchanged) when the evidence does not say to move it. A task \
            you leave out keeps its estimate.
            - Only the tasks under "Tasks to re-estimate" may appear, each at most once.
            - You may read the repository and run `br show` and `br list`. Change nothing.

            Reply with JSON {"estimates": [{"id": "...", "minutes": 30, "reason": "..."}]}.
            """,
            "## The plan\n" + (plan.isEmpty ? "(The plan text is not available.)" : plan),
        ]
        if let block = calibration?.reestimateBlock, !block.isEmpty { sections.append(block) }
        if let swarmRatio {
            sections.append("## This swarm so far\nIts finished tasks took \(String(format: "%.2f", swarmRatio))× "
                            + "the estimates they had when claimed (median).")
        }
        let closed = tasks.filter(\.isClosed)
        if !closed.isEmpty {
            sections.append((["## Finished tasks"] + closed.map(finishedLine)).joined(separator: "\n"))
        }
        let open = tasks.filter { !$0.isClosed }
        sections.append((["## Tasks to re-estimate"] + open.map(openBlock)).joined(separator: "\n\n"))
        return sections.joined(separator: "\n\n")
    }

    /// The prompt as the one argument a harness gets: a pointer to the file the whole prompt was
    /// written to (the intake's folder, readable to the seat). The plan alone can pass Linux's
    /// 128 KiB limit for one argument, which killed Codex in its container with E2BIG; the encode
    /// round points at its plan file the same way.
    public static func pointerPrompt(file: String) -> String {
        """
        Your complete instructions, the plan and the tasks to re-estimate are in the file \(file). \
        Read all of it first, then follow it exactly. Reply with JSON \
        {"estimates": [{"id": "...", "minutes": 30, "reason": "..."}]}.
        """
    }

    /// One estimator turn's request: read-only in the project, with the folders and files the
    /// intake's request named (`NamedPaths`). The prompt file is in the intake's own folder, which
    /// the policy grants as the schema's folder; it is not listed as a named file, because the
    /// deny list covers Flight Deck's data and every runtime refuses a named path it covers.
    public static func request(seat: ModelChoice, project: URL, schema: URL, promptFile: URL, prompt: String,
                               resume: String?, account: AgentAccountRef?, namedPaths: [String]) -> HeadlessRequest {
        let named = NamedPaths.split(namedPaths)
        return HeadlessRequest(agent: seat.agent, model: seat.model, effort: seat.effort, cwd: project,
                               readableDirs: named.folders, prompt: prompt + NamedPaths.promptSection(namedPaths),
                               schemaFile: schema, schemaJSON: schemaJSON, resumeSessionID: resume,
                               access: .readOnly, account: account, readableFiles: named.files, namedFolders: named.folders)
    }

    /// Why a turn could not start, for the swarm log: the error's first line, the home folder
    /// shortened to `~`, at most 160 characters.
    public static func failureReason(_ error: Error, home: String = NSHomeDirectory()) -> String {
        let line = String(describing: error).split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return String(line.replacingOccurrences(of: home, with: "~").prefix(160))
    }

    private static func finishedLine(_ task: TaskFacts) -> String {
        var line = "- \(task.id) \"\(task.title)\" (\(kindAndWave(task))): "
        if let actual = task.actual {
            let estimate = task.estimateAtClaim.map { "estimate \($0)" } ?? "no estimate"
            line += "took \(Int(actual.rounded())) min (\(estimate))."
        } else {
            line += task.status == TaskSet.Status.deferred.rawValue ? "deferred." : "done, its time not recorded."
        }
        if let reason = task.closeReason, !reason.isEmpty { line += " Close reason: \(reason)." }
        if !task.files.isEmpty { line += " Files changed: \(task.files.joined(separator: ", "))." }
        if !task.history.isEmpty { line += " Estimate history: \(history(task.history))." }
        return line
    }

    private static func openBlock(_ task: TaskFacts) -> String {
        var lines = ["### \(task.id): \(task.title)"]
        var status = "Status: \(task.status == TaskSet.Status.inProgress.rawValue ? "in progress" : task.status) (\(kindAndWave(task)))"
        if let holder = task.holder { status += ", held by \(holder)" }
        lines.append(status + ".")
        var estimate = "Estimate: " + (task.current.map { "\($0) min" } ?? "none")
        if let original = task.original, original != task.current { estimate += ", \(original) min originally" }
        lines.append(estimate + ".")
        if !task.history.isEmpty { lines.append("Estimate history: \(history(task.history)).") }
        if let elapsed = task.elapsed {
            lines.append("In progress for \(Int(elapsed.rounded())) min so far: give its total minutes, not the remaining ones.")
        }
        if let d = task.description, !d.isEmpty { lines.append("Description: \(d)") }
        if let a = task.acceptance, !a.isEmpty { lines.append("Acceptance: \(a)") }
        return lines.joined(separator: "\n")
    }

    private static func kindAndWave(_ task: TaskFacts) -> String {
        ((task.kind.map { ["kind \($0)"] } ?? []) + ["wave \(task.wave + 1)"]).joined(separator: ", ")
    }

    private static func history(_ changes: [EstimateChange]) -> String {
        changes.map { change in
            var step = "\(change.source) " + (change.from.map { "\($0) → \(change.to)" } ?? "\(change.to)")
            if let reason = change.reason, !reason.isEmpty { step += " (\(reason))" }
            return step
        }.joined(separator: "; ")
    }

    public enum Problem: Error, Equatable {
        case unknownTask(String), outOfRange(String, Int), duplicate(String)
        /// The reply did not decode as `Output`; the decoder's own words, for the repair turn only.
        case unreadable(String)

        public var message: String {
            let range = ChangeSetValidator.estimateRange
            return switch self {
            case .unknownTask(let id): "`\(id)` is not a task left to re-estimate"
            case .outOfRange(let id, let minutes):
                "`\(id)` has \(minutes) minutes, outside \(range.lowerBound) to \(range.upperBound)"
            case .duplicate(let id): "`\(id)` is estimated more than once"
            case .unreadable: "the estimator's answer could not be read"
            }
        }
    }

    /// `open` = ids of tasks not done when the run started.
    public static func validate(_ output: Output, open: Set<String>) -> Result<[Estimate], Problem> {
        var seen = Set<String>()
        for estimate in output.estimates {
            guard open.contains(estimate.id) else { return .failure(.unknownTask(estimate.id)) }
            guard ChangeSetValidator.estimateRange.contains(estimate.minutes) else {
                return .failure(.outOfRange(estimate.id, estimate.minutes))
            }
            guard seen.insert(estimate.id).inserted else { return .failure(.duplicate(estimate.id)) }
        }
        return .success(output.estimates)
    }

    /// The repair turn's prompt, on the same session.
    public static func correction(_ problem: Problem) -> String {
        let range = ChangeSetValidator.estimateRange
        var why = problem.message
        if case .unreadable(let detail) = problem { why += " as the JSON the schema asks for (\(detail))" }
        return """
        Your estimates failed validation: \(why). Reply again with the whole JSON \
        {"estimates": [...]}, corrected: only ids under "Tasks to re-estimate", each at most once, \
        with whole minutes from \(range.lowerBound) to \(range.upperBound).
        """
    }

    /// The `git log -E --grep` pattern for the commits that cite `id`: the whole id only, so
    /// `fd-1` matches "fd-1: x" and "(fd-1)" but not "fd-10" or "fd-1.2".
    public static func commitGrepPattern(_ id: String) -> String {
        let escaped = id.map { #"\^$.[]|()*+?{}"#.contains($0) ? "\\\($0)" : String($0) }.joined()
        return "(^|[^[:alnum:]._-])\(escaped)([^[:alnum:]._-]|$)"
    }
}
