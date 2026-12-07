import FleetKit
import Foundation

enum IntakeTone: Equatable { case live, attention, failure, quiet }
struct IntakeGlyph: Equatable { let symbol: String; let tone: IntakeTone }

/// The Sessions list's intake rows, as decisions (MOBILE-UI: a decision reachable without
/// SwiftUI is one a test can run). Words follow spec §3: tasks, agents, Flight Control.
enum IntakeRowStyle {
    static func ordered(_ intakes: [WireIntakeSummary]) -> [WireIntakeSummary] {
        func rank(_ s: WireIntakeSummary) -> Int {
            if s.needsAttention || threadsNeedingYou(s) > 0 { return 0 }
            if s.runStatus == "running" || s.runStatus == "paused" || s.state == "triaging" { return 1 }
            return 2
        }
        return intakes.sorted { a, b in
            rank(a) != rank(b) ? rank(a) < rank(b) : a.createdAt > b.createdAt
        }
    }

    /// Ask threads waiting on the person (`threadsNeedingYou` is nil from a Mac without threads).
    static func threadsNeedingYou(_ s: WireIntakeSummary) -> Int { s.threadsNeedingYou ?? 0 }

    /// The row's own badge: how many of its ask threads wait on the person.
    static func threadsBadge(_ s: WireIntakeSummary) -> String? {
        let n = threadsNeedingYou(s)
        return n == 0 ? nil : "\(n) \(n == 1 ? "ask needs" : "asks need") you"
    }

    static func badge(_ intakes: [WireIntakeSummary]?) -> String? {
        let n = intakes?.filter { $0.needsAttention || threadsNeedingYou($0) > 0 }.count ?? 0
        return n == 0 ? nil : "\(n) \(n == 1 ? "needs" : "need") you"
    }

    static func presetName(_ raw: String?) -> String? {
        switch raw {
        case "bead": "Single task"
        case "sketch": "Sketch"
        case "featurePlan": "Feature plan"
        case "fullPlan": "Full plan"
        case nil: nil
        default: raw
        }
    }

    static func glyph(_ s: WireIntakeSummary) -> IntakeGlyph {
        switch s.state {
        case "failed", "interrupted": IntakeGlyph(symbol: "exclamationmark", tone: .failure)
        case "needsAnswers": IntakeGlyph(symbol: "questionmark", tone: .attention)
        case "awaitingChoice", "review", "partiallyReleased": IntakeGlyph(symbol: "diamond", tone: .attention)
        // Release only means planning finished: a checkmark waits for every task to be closed.
        case "released":
            switch s.execution {
            case "executing": IntakeGlyph(symbol: "bolt.fill", tone: .live)
            case "starting": IntakeGlyph(symbol: "airplane", tone: .live)
            case "blocked": IntakeGlyph(symbol: "hand.raised.fill", tone: .attention)
            case "unstaffed": IntakeGlyph(symbol: "exclamationmark", tone: .attention)
            case "stalled": IntakeGlyph(symbol: "exclamationmark.triangle.fill", tone: .attention)
            case "waitingOnYou": IntakeGlyph(symbol: "person.fill.questionmark", tone: .attention)
            case "paused": IntakeGlyph(symbol: "pause.fill", tone: .attention)
            // Not an error and nothing for you to do: it waits on something else closing.
            case "waiting": IntakeGlyph(symbol: "hourglass", tone: .quiet)
            default: IntakeGlyph(symbol: "checkmark", tone: .quiet)
            }
        default:
            if s.needsAttention { IntakeGlyph(symbol: "pause.fill", tone: .attention) }
            else if s.runStatus == "running" || s.state == "triaging" { IntakeGlyph(symbol: "airplane", tone: .live) }
            else { IntakeGlyph(symbol: "pause.fill", tone: .quiet) }
        }
    }

    /// Whether a row's clock may drop to once a minute (`ClockPolicy.tickInterval`): only an
    /// intake that is working — a running round, or triage — needs a second hand.
    static func clockIsIdle(_ s: WireIntakeSummary) -> Bool {
        s.runStatus != "running" && s.state != "triaging"
    }

    static func stateWord(_ s: WireIntakeSummary) -> String {
        switch s.state {
        case "triaging": "Triaging"
        case "needsAnswers": "Needs answers"
        case "awaitingChoice": "Choose fidelity"
        case "parked": "Parked"
        // Keyed on the run, never on `needsAttention`: a paused intake is paused whether or not
        // it is waiting on you, and the intake screen's header reads this word.
        case "shaping":
            switch s.runStatus {
            case "paused": "Paused"
            case "stopped": "Stopped"
            case "failed": "Failed"
            default: "Shaping"
            }
        case "review": "Ready for review"
        case "releasing": "Releasing"
        case "released": WireIntakeSummary.executionWord(s.execution) ?? "Released"
        case "partiallyReleased": WireIntakeSummary.executionWord(s.execution).map { "Partly released · \($0)" } ?? "Partly released"
        case "failed": "Failed"
        case "interrupted": "Interrupted"
        default: "Flight Control"
        }
    }

    /// Always the state word (spec §4.1): the round name lives in `fact`, and a pill carrying it
    /// too read "REFINE 2 · Refine 2 · 12:54".
    static func pill(_ s: WireIntakeSummary) -> String { stateWord(s) }

    static func fact(_ s: WireIntakeSummary, clock: String?) -> String? {
        switch s.state {
        case "needsAnswers":
            return s.questionCount.map { "\($0) question\($0 == 1 ? "" : "s")" }
        case "released", "partiallyReleased":
            guard let count = s.releasedTaskCount else { return nil }
            let tasks = "\(count) task\(count == 1 ? "" : "s")"
            // The Mac's read of the tasks: what is done, not just what was written.
            switch (s.execution, s.releasedTasksDone) {
            case ("completed", _?): return count == 1 ? "1 task done" : "All \(tasks) done"
            case ("waiting", let done?):
                return "\(done) of \(tasks) done" + (s.waitingOn.map { " · waits on \($0)" } ?? "")
            case ("executing", let done?), ("starting", let done?), ("blocked", let done?), ("waitingOnYou", let done?),
                 ("stalled", let done?), ("unstaffed", let done?), ("paused", let done?): return "\(done) of \(tasks) done"
            default: return "Released \(tasks)"
            }
        case "shaping":
            var parts = [s.now, clock].compactMap { $0 }
            if let d = s.agentsDone, let t = s.agentsTotal { parts.append("\(d) of \(t) agents") }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case "failed", "interrupted":
            return s.haltReason
        default:
            return nil
        }
    }
}

struct IntakeBanner: Equatable, Identifiable {
    let id: UUID
    let project: String
    let title: String
    let subtitle: String
}

/// In-app attention (spec §4.2, D4). A banner is a TRANSITION heard live: an intake the phone
/// already knew, which did not need you, now does. Never from a snapshot — a reconnect would
/// otherwise announce everything already waiting — and never over that intake's own screen.
enum BannerPolicy {
    static func banners(previous: [UUID: WireIntakeSummary], next: [WireIntakeSummary],
                        project: String, onScreen: UUID?) -> [IntakeBanner] {
        next.compactMap { s in
            guard s.needsAttention, let before = previous[s.id], !before.needsAttention, s.id != onScreen else { return nil }
            let words: String = switch s.state {
            case "needsAnswers": "needs answers"
            case "awaitingChoice": "is ready to plan"
            case "review", "partiallyReleased": "is ready for review"
            case "failed": "failed"
            case "interrupted": "was interrupted"
            // A released plan needs you only when its swarm paused itself and its tasks wait on a Resume.
            case "released": "is waiting: its swarm paused"
            default: "is paused"
            }
            // No fact → just the project: the state word would only repeat the title's words.
            let subtitle = IntakeRowStyle.fact(s, clock: nil).map { "\(project) · \($0)" } ?? project
            return IntakeBanner(id: s.id, project: project, title: "\(s.title) \(words)", subtitle: subtitle)
        }
    }
}

/// Count-up clocks (spec §3). `offset` is the Mac's clock minus the phone's, from the last
/// detail's `servedAt`, so skew never shows; `frozenAt` is when the link was lost.
enum ClockPolicy {
    static func elapsed(since: Date, now: Date, offset: TimeInterval, frozenAt: Date?) -> TimeInterval {
        let end = (frozenAt ?? now).addingTimeInterval(offset)
        return max(0, end.timeIntervalSince(since))
    }

    static func text(_ interval: TimeInterval) -> String {
        let t = Int(interval.rounded(.down))
        let (h, m, s) = (t / 3600, (t % 3600) / 60, t % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func tickInterval(elapsed: TimeInterval, idle: Bool) -> TimeInterval {
        idle && elapsed > 60 ? 60 : 1
    }
}
