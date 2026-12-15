import FleetKit
import Foundation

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

    /// FleetKit's rule (`WireIntakeSummary.glyph`), which the Mac's sidebar draws too.
    static func glyph(_ s: WireIntakeSummary) -> IntakeGlyph { s.glyph }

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
    /// A partial release that lands says only Landing here: both took three lines of the row. Its tile
    /// and the intake's own screen still tell that it is partial.
    static func pill(_ s: WireIntakeSummary) -> String {
        s.state == "partiallyReleased" && s.execution == "landing" ? WireIntakeSummary.executionWord(s.execution)! : stateWord(s)
    }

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
            case (_?, let done?): return "\(done) of \(tasks) done"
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
    /// It says that a landing stopped: it gets the Mac's line when that comes, and goes when the landing goes on.
    var isLanding = false
}

/// In-app attention (spec §4.2, D4). A banner is a TRANSITION heard live: an intake the phone
/// already knew, which did not need you, now does. Never from a snapshot — a reconnect would
/// otherwise announce everything already waiting — and never over that intake's own screen. A
/// landing that stops is a transition of its own: a partial release already needed you.
enum BannerPolicy {
    static func banners(previous: [UUID: WireIntakeSummary], next: [WireIntakeSummary],
                        swarms: [WireSwarm] = [], project: String, onScreen: UUID?) -> [IntakeBanner] {
        next.compactMap { s in
            guard let before = previous[s.id], s.id != onScreen else { return nil }
            if s.landingNeedsYou == true, before.landingNeedsYou != true {
                return landingStopped(s, swarms: swarms, project: project)
            }
            if before.landingNeedsYou == true {
                // It needed you already, so `needsAttention` does not tell that something else does now.
                guard let reason = reasonBesideLanding(s), reason != reasonBesideLanding(before) else { return nil }
            } else {
                guard s.needsAttention, !before.needsAttention else { return nil }
            }
            if let words = executionWords(s) { return banner(s, words, project: project) }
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
            return banner(s, words, project: project)
        }
    }

    /// What needs you apart from a stopped landing; nil when nothing does.
    private static func reasonBesideLanding(_ s: WireIntakeSummary) -> String? {
        guard s.needsAttention else { return nil }
        switch s.state {
        case "released": return s.execution == "landing" ? nil : s.execution
        // Always needs attention, so only the values that ask at once can be told from the ones that do not.
        case "partiallyReleased": return s.execution == "blocked" || s.execution == "waitingOnYou" ? s.execution : nil
        default: return s.state
        }
    }

    /// Why a released intake's tasks need you; nil for a value whose words are its state's.
    private static func executionWords(_ s: WireIntakeSummary) -> String? {
        guard s.state == "released" || s.state == "partiallyReleased" else { return nil }
        switch s.execution {
        case "blocked": return "is blocked"
        case "waitingOnYou": return "is waiting on you"
        case "stalled": return "has stalled"
        case "unstaffed": return "has tasks with no agent"
        default: return nil
        }
    }

    /// The Mac's own line says why. Only the swarm has it, and the swarm comes in an event of its own:
    /// until it does, the words say no more than the phone knows (`FlightControlModel.swarmsChanged`).
    static func landingStopped(_ s: WireIntakeSummary, swarms: [WireSwarm], project: String) -> IntakeBanner {
        guard let reason = LandingStyle.reason(for: s.id, in: swarms) else { return banner(s, "is waiting: its landing stopped", project: project, isLanding: true) }
        // The line is the title, which has two lines to show it on; the subtitle is cut at one.
        return IntakeBanner(id: s.id, project: project, title: reason, subtitle: "\(project) · \(s.title)", isLanding: true)
    }

    private static func banner(_ s: WireIntakeSummary, _ words: String, project: String, isLanding: Bool = false) -> IntakeBanner {
        // No fact → just the project: the state word would only repeat the title's words.
        let subtitle = IntakeRowStyle.fact(s, clock: nil).map { "\(project) · \($0)" } ?? project
        return IntakeBanner(id: s.id, project: project, title: "\(s.title) \(words)", subtitle: subtitle, isLanding: isLanding)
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
