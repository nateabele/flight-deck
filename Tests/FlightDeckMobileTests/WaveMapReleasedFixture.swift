import FleetKit
import Foundation

/// A released plan at the scale that broke the map: 66 tasks over 19 waves. Wave 1 holds three
/// finished tasks, one in progress whose agent (QuietChapel) is blocked on a question, and an
/// outside gate ("External: Security S1 landed on master", a deferred context task) that holds
/// the 61 waiting tasks of the other 18 waves. Shared by the model's tests and the render harness.
enum WaveMapReleasedFixture {
    static let gate = "lib-gate"
    static let finished = ["lib-3my", "lib-4qa", "lib-5ze"]
    static let running = "lib-6rt"
    static let etaNow = Date(timeIntervalSinceReferenceDate: 800_000_000)

    static let blocker = WireTaskBlocker(
        key: "cache-block", agentName: "QuietChapel",
        summary: "Which store should own the cache: the shared one, or a new per-window one?",
        since: etaNow.addingTimeInterval(-40 * 60),
        fields: [WireBlockerField(id: "store", label: "Which store owns the cache", kind: "choice",
                                  options: ["The shared store", "A per-window store"])])

    /// The 61 waiting tasks, spread 4, 4, ... then 3 over waves 2 to 19.
    static let waiting: [(id: String, wave: Int, title: String)] = {
        let areas = ["session list", "settings pane", "search index", "tab restore", "clipboard bridge", "log viewer",
                     "notification center", "theme loader", "key bindings", "sidebar", "command palette", "update checker",
                     "crash reporter", "export dialog", "import wizard", "audit trail", "backup job", "release notes"]
        let verbs = ["Move the", "Cover the", "Document the", "Replace the legacy lookups in the"]
        var out: [(String, Int, String)] = []
        var n = 0
        for wave in 1...18 {
            for slot in 0..<(wave <= 7 ? 4 : 3) {
                n += 1
                out.append(("lib-\(100 + n)", wave, "\(verbs[slot % verbs.count]) \(areas[(wave - 1 + slot) % areas.count]) onto the shared settings store"))
            }
        }
        return out
    }()

    static let review: WireReleaseReview = {
        var dependsOn: [String: [String]] = [:]
        // Wave 2 waits on the gate; every later task on the first task of the wave before.
        let firstOf = Dictionary(grouping: waiting, by: { $0.wave }).mapValues { $0[0].id }
        for task in waiting { dependsOn[task.id] = task.wave == 1 ? [gate] : [firstOf[task.wave - 1]!] }
        var neededBy: [String: [String]] = [:]
        for (id, deps) in dependsOn { for dep in deps { neededBy[dep, default: []].append(id) } }
        func ordered(_ id: String) -> [String] { waiting.map { $0.id }.filter { neededBy[id]?.contains($0) ?? false } }

        var tasks: [WireReviewTask] = []
        let doneTitles = ["Audit the settings schema", "Add the migration table", "Wire the loader to the schema"]
        for (i, id) in finished.enumerated() {
            tasks.append(WireReviewTask(op: i, id: id, title: doneTitles[i], origin: "new", type: "task", priority: i == 0 ? 1 : 2,
                                        description: "Read every place the settings file is parsed and list what the schema must cover, so the migration has a checklist to follow.",
                                        shownID: id, wave: 0, dependsOnIDs: [], neededByIDs: [], status: "done",
                                        holder: "PinkPelican", estimateMinutes: 45, actualMinutes: [31, 18, 24][i]))
        }
        tasks.append(WireReviewTask(op: 3, id: running, title: "Move the cache layer to the shared store", origin: "new", type: "task",
                                    priority: 1, description: "The cache is rebuilt per window today. Give it one owner.",
                                    shownID: running, wave: 0, dependsOnIDs: [], neededByIDs: [], status: "inProgress",
                                    holder: "QuietChapel", blocker: blocker, estimateMinutes: 40, elapsedMinutes: 22))
        for (i, task) in waiting.enumerated() {
            tasks.append(WireReviewTask(op: 4 + i, id: task.id, title: task.title, origin: "new", type: "task", priority: 2,
                                        shownID: task.id, wave: task.wave, dependsOnIDs: dependsOn[task.id] ?? [],
                                        neededByIDs: ordered(task.id), status: "blocked", estimateMinutes: 25))
        }
        let context = WireContextTask(id: gate, title: "External: Security S1 landed on master", shownID: gate, wave: 0,
                                      status: "deferred", dependsOnIDs: [],
                                      neededByIDs: waiting.filter { $0.wave == 1 }.map { $0.id })
        var review = WireReleaseReview(state: "released", summary: "", canRelease: false, releaseButton: "Release",
                                       confirmation: "", canSendBack: false, tasks: tasks, contextTasks: [context])
        review.progress = "Released: 3 done · 1 in progress · 61 blocked"
        review.projectETA = WireProjectETA(minutes: 900, floorMinutes: 700, cap: 3, unestimated: 0, waitingOutside: 1,
                                           etaAt: etaNow.addingTimeInterval(900 * 60), paused: false, currentWave: 1, waveCount: 19)
        review.waveSpans = (0..<19).map { WireWaveSpan(wave: $0, minutes: $0 == 0 ? 20 : 45) }
        review.execution = "blocked"
        return review
    }()

    /// The same plan before release: no live status, nothing running.
    static var inReview: WireReleaseReview {
        var r = review
        r.state = "review"
        r.canRelease = true
        r.progress = nil
        r.execution = nil
        r.projectETA?.currentWave = nil
        r.tasks = r.tasks.map { var t = $0; t.status = t.dependsOnIDs?.isEmpty == true ? "ready" : "blocked"; t.holder = nil
            t.blocker = nil; t.actualMinutes = nil; t.elapsedMinutes = nil; return t }
        return r
    }
}
