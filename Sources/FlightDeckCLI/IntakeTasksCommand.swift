import FleetKit
import Foundation

// `flightdeck intake tasks ID [--fresh] [--json]`: the Tasks view the desktop draws for an intake
// in review or released, over `intake.tasks` (`IntakeTasksWire.swift`). The Mac builds every figure
// from the desktop's own models; this file only words them, so a number here is the number there.

enum IntakeTasksArguments {
    static func parse(_ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let token = try c.requirePositional("intake tasks: missing id")
        guard let id = UUID(uuidString: token) else {
            throw CLIUsageError("intake tasks: requires a full UUID, got \"\(token)\"")
        }
        var fresh = false
        while let flag = c.nextFlag() {
            switch flag {
            case "--fresh": fresh = true
            default: throw CLIArguments.Cursor.unknownFlag(flag, in: "intake tasks")
            }
        }
        try c.end(verb: "intake tasks")
        return .intakeTasks(id: id, fresh: fresh)
    }
}

enum IntakeTasksOutput {
    /// The refusal as a sentence, nil for a code the Mac sent its own words for.
    static func refusal(_ code: String) -> String? {
        switch code {
        case "unknown_intake": "No intake has that id."
        case "intake_moved_on": "That intake has no task view: its plan is not in review or released."
        case "review_unavailable": "The task graph could not be read, so the tasks cannot be checked for drift. Try again."
        default: nil
        }
    }

    /// What a script gets on stdout when the Mac refuses: the code, and the sentence on stderr says it.
    static func refusalJSON(_ code: String, _ sentence: String?) -> String {
        CLIOutput.json(["error": code, "message": sentence ?? code])
    }

    /// The task table, then what the table cannot hold: the project ETA, drift and any caveat on
    /// the live status.
    static func text(_ tasks: WireIntakeTasks) -> String {
        let review = tasks.review
        var rows = [["ID", "TITLE", "STATUS", "HOLDER", "BLOCKED", "WAVE", "ETA"]]
        for task in review.tasks {
            rows.append([
                task.shownID ?? "-", task.title + (task.isDropped ? " (dropped)" : ""), task.status ?? "-",
                task.holder ?? "-", task.blocker.map(\.agentName) ?? "-",
                // 0-based on the wire; a person counts from 1, as the desktop's bar does.
                task.wave.map { String($0 + 1) } ?? "-", eta(task),
            ])
        }
        var lines = [review.state == "review" ? "In review: \(review.summary)" : "\(review.progress ?? "Released: " + review.summary)"]
        lines.append(review.tasks.isEmpty ? "No tasks." : CLIOutput.columns(rows))
        if let eta = review.projectETA { lines.append(projectETA(eta)) }
        for task in review.tasks {
            guard let drift = task.drift else { continue }
            lines.append("Drift: \(task.shownID ?? task.id) \(drift.kind)\(drift.confirmed ? " (confirmed)" : ""): \(drift.reason)")
        }
        if !tasks.estimateHistory.isEmpty { lines.append("\(tasks.estimateHistory.count) estimate changes (--json lists them)") }
        if tasks.liveStatus == "stale" {
            lines.append("Live status may be out of date: the task store did not answer in time.")
        }
        return lines.joined(separator: "\n")
    }

    /// "~25m" for a task's own estimate, "~?" for a stand-in, and what it took or has run once it has.
    private static func eta(_ task: WireReviewTask) -> String {
        if let actual = task.actualMinutes { return "took \(actual)m" }
        let estimate = task.estimateMinutes.map { "~\($0)m" } ?? "-"
        let word = task.estimateIsFallback == true ? "~?" : estimate
        guard let elapsed = task.elapsedMinutes else { return word }
        return "\(elapsed)m of \(word)\(task.overrun == true ? " (over)" : "")"
    }

    private static func projectETA(_ eta: WireProjectETA) -> String {
        var line = "ETA ~\(eta.minutes)m at \(eta.cap) agents (floor \(eta.floorMinutes)m)"
        if let wave = eta.currentWave, let count = eta.waveCount { line += ", wave \(wave) of \(count)" }
        if eta.paused == true { line += ", paused" }
        if eta.unestimated > 0 { line += ", \(eta.unestimated) without an estimate" }
        return line
    }
}
