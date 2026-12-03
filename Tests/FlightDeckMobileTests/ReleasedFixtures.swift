import FleetKit
import Foundation
@testable import FlightDeckMobile

/// Released plans for the Now view's tests and render: built from compact rows, so a test says
/// only what it is about.
enum ReleasedFixtures {
    /// One task as a released row. `after` ids become both `dependsOnIDs` and the other side's `neededByIDs`
    /// (`review(_:context:)` closes the edges).
    static func task(_ id: String, _ status: String, wave: Int = 0, after: [String] = [], title: String? = nil,
                     holder: String? = nil, blocker: WireTaskBlocker? = nil, dropped: Bool = false,
                     estimate: Int? = nil, elapsed: Int? = nil, actual: Int? = nil) -> WireReviewTask {
        WireReviewTask(op: 0, id: id, title: title ?? "Task \(id)", origin: "new", isDropped: dropped,
                       dependsOn: after.map { "Task \($0)" }, shownID: id, wave: wave, dependsOnIDs: after, neededByIDs: [],
                       status: status, holder: holder, blocker: blocker, estimateMinutes: estimate,
                       elapsedMinutes: elapsed, actualMinutes: actual)
    }

    static func context(_ id: String, _ status: String, wave: Int = 0, title: String? = nil, after: [String] = []) -> WireContextTask {
        WireContextTask(id: id, title: title ?? "Context \(id)", shownID: id, wave: wave, status: status, dependsOnIDs: after)
    }

    static func blocker(agent: String = "QuietChapel", summary: String = "Need the retention period: 30, 90 or 365 days?",
                        since: Date? = nil) -> WireTaskBlocker {
        WireTaskBlocker(key: "k-\(agent)", agentName: agent, summary: summary, since: since)
    }

    /// A released review whose `neededByIDs` are filled in from the tasks' `dependsOnIDs`.
    static func review(_ tasks: [WireReviewTask], context: [WireContextTask] = [], execution: String? = nil,
                       state: String = "released") -> WireReleaseReview {
        var needed: [String: [String]] = [:]
        for t in tasks { for d in t.dependsOnIDs ?? [] { needed[d, default: []].append(t.id) } }
        for c in context { for d in c.dependsOnIDs { needed[d, default: []].append(c.id) } }
        var tasks = tasks
        for i in tasks.indices { tasks[i].neededByIDs = needed[tasks[i].id] ?? [] }
        let context = context.map { c -> WireContextTask in
            var c = c
            c.neededByIDs = needed[c.id] ?? []
            return c
        }
        return WireReleaseReview(state: state, summary: "", canRelease: false, releaseButton: "", confirmation: "",
                                 tasks: tasks, contextTasks: context.isEmpty ? nil : context, execution: execution)
    }

    static let gateID = "lib-gate"
    static let blockedID = "lib-4"

    /// 66 tasks: 3 done, 1 running with its agent asking you (`QuietChapel`), 62 waiting across 19
    /// waves: 61 on an external gate (a context task, deferred) and one on the blocked task.
    static func security(now: Date = Date()) -> WireReleaseReview {
        var tasks: [WireReviewTask] = (1...3).map { task("lib-\($0)", "done", title: titles[$0 % titles.count], actual: 12 + $0) }
        tasks.append(task(blockedID, "inProgress", wave: 1, after: ["lib-1"], title: "Pick the audit log retention period",
                          holder: "QuietChapel",
                          blocker: blocker(summary: "Need the audit log retention period. The policy says only \"reasonable\": 30, 90 or 365 days?",
                                           since: now.addingTimeInterval(-14 * 60)),
                          estimate: 25, elapsed: 18))
        for k in 5...65 {
            tasks.append(task("lib-\(k)", "blocked", wave: 1 + (k - 5) * 18 / 60, after: [gateID],
                              title: "\(titles[k % titles.count]), part \(k)"))
        }
        tasks.append(task("lib-66", "blocked", wave: 2, after: [blockedID], title: "Document the retention setting"))
        var review = Self.review(tasks, context: [context(gateID, "deferred", title: "External: Security S1 landed on master")],
                                 execution: "waiting")
        review.projectETA = WireProjectETA(minutes: 95, floorMinutes: 60, cap: 3, unestimated: 0, waitingOutside: 1,
                                           etaAt: now.addingTimeInterval(95 * 60), currentWave: 2, waveCount: 19)
        return review
    }

    static let titles = [
        "Add a retry budget to the sync client", "Move session tokens into the keychain", "Rotate the signing keys on a schedule",
        "Redact addresses from the request log", "Cap upload size at the edge", "Backfill the audit table",
        "Split the admin routes from the public ones", "Require re-auth before changing the email address",
        "Write the incident runbook for token leaks", "Gate the export endpoint behind a scope",
    ]
}
