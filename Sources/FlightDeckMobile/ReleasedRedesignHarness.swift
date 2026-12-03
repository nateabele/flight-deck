import FleetKit
import SwiftUI

/// The real `IntakeScreen` on a released plan (66 tasks in 19 waves, an external gate holding 61
/// of them, one agent blocked on a question), for `ReleasedRedesignUITests` to tap through: the Now
/// tab, the Map, the List and the task screens they open. The stack and the destinations are the app's
/// (`FleetModel.path`, `ReviewTaskScreen`); the Mac is `ReleasedRedesignMac`, which answers reads
/// and acks a reply, and the next read shows the block gone. Generated, not recorded.
///
/// `-ReleasedVariant waiting` is the intake held by the gate alone (no agent asking), and
/// `-ReleasedVariant review` the same plan still in review, for the Drop and Undo on its map.
struct ReleasedRedesignHarness: View {
    @State private var fleet = FleetModel(store: InMemoryPairedMacStore())
    @State private var mac = ReleasedRedesignMac(variant: .current)
    @State private var model: IntakeDetailModel?

    var body: some View {
        NavigationStack(path: Bindable(fleet).path) {
            if let model {
                IntakeScreen(id: ReleasedRedesignFixture.id, model: model, fleet: fleet)
                    .navigationDestination(for: IntakeRoute.self) { route in
                        if case .reviewTask(let intake, let task) = route {
                            ReviewTaskScreen(intake: intake, taskID: task, model: fleet.flightControl.detailModel(for: intake),
                                             review: fleet.flightControl.reviewModel(for: intake),
                                             flightControl: fleet.flightControl)
                        } else {
                            Text("Not part of this harness")
                        }
                    }
            }
        }
        // `-ReleasedDark YES`: neither `-AppleInterfaceStyle` nor `XCUIDevice.appearance` reached the app on the simulator.
        .preferredColorScheme(UserDefaults.standard.bool(forKey: "ReleasedDark") ? .dark : nil)
        .onAppear {
            guard model == nil else { return }
            fleet.intakeSeam = mac
            let detail = fleet.flightControl.detailModel(for: ReleasedRedesignFixture.id)
            detail.refresh()
            model = detail
        }
    }
}

/// A stand-in Mac for one intake: reads answer from `review` and `detail`; a blocker reply is acked
/// and shows as cleared on the next read, a Drop or Undo as it would on the real one.
@MainActor
final class ReleasedRedesignMac: IntakeFetching, ReviewFetching, IntakeCommanding {
    private var review: WireReleaseReview
    private var detail: WireIntakeDetail
    private var cleared = false
    private var pendingClear = false

    init(variant: ReleasedRedesignFixture.Variant) {
        (review, detail) = ReleasedRedesignFixture.make(variant)
    }

    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        applyReply()
        then(.success(ifNot == detail.etag ? nil : detail))
    }

    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        then(.failure(.disconnected))
    }

    func intakeReview(_ id: UUID, then: @escaping (Result<WireReleaseReview, FleetRequestError>) -> Void) {
        applyReply()
        then(.success(review))
    }

    func sendIntake(_ command: FleetCommand, then: @escaping (Result<Void, FleetRequestError>) -> Void) {
        switch command {
        case .intakeBlockerReply(_, _, let task, let key, _, _):
            guard !cleared, review.tasks.first(where: { $0.id == task })?.blocker?.key == key else {
                return then(.failure(.server(code: "not_blocked")))
            }
            pendingClear = true
            then(.success(()))
        case .intakeReviewOp(_, _, let op, let action):
            guard let i = review.tasks.firstIndex(where: { action == "drop" ? $0.op == op : $0.undoOp == op }) else {
                return then(.failure(.server(code: "unknown_op")))
            }
            review.tasks[i].isDropped = action == "drop"
            review.tasks[i].undoOp = action == "drop" ? op : nil
            then(.success(()))
        default:
            then(.failure(.server(code: "not_allowed")))
        }
    }

    /// The agent has its answer: the block is gone, the task runs on, and the intake no longer waits on you.
    private func applyReply() {
        guard pendingClear else { return }
        pendingClear = false
        cleared = true
        for i in review.tasks.indices where review.tasks[i].blocker != nil { review.tasks[i].blocker = nil }
        review.execution = "executing"
        detail.summary.execution = "executing"
        detail.summary.needsAttention = false
        detail.etag = "released-replied"
        detail.reviewTag = "released-replied"
    }
}

enum ReleasedRedesignFixture {
    enum Variant: String {
        case blocked, waiting, review

        static var current: Variant {
            UserDefaults.standard.string(forKey: "ReleasedVariant").flatMap(Variant.init(rawValue:)) ?? .blocked
        }
    }

    static let id = UUID(uuidString: "7A5C0000-0000-4000-8000-000000000201")!
    static let project = UUID(uuidString: "7A5C0000-0000-4000-8000-000000000002")!
    static let gateID = "lib-sec1"
    static let gateTitle = "External: Security S1 landed on master"
    static let agent = "QuietChapel"
    /// The wave 1 task whose agent asks, and the last wave's task that waits on nothing else.
    static let blockedTitle = "Wire the session cache"
    static let lastTitle = "Seal the release notes"
    static let question = "Two designs fit the cache. Which key should it use?"

    /// Tasks per wave: wave 1 has four, the other eighteen share 62.
    static let waveSizes = [4] + (0..<18).map { $0 % 9 < 4 ? 4 : 3 }

    static func make(_ variant: Variant) -> (WireReleaseReview, WireIntakeDetail) {
        let released = variant != .review
        let nodeID = { (n: Int) in released ? "lib-" + String(n + 1_296, radix: 36) : "new:t\(n)" }
        var ids: [[String]] = []
        var n = 0
        for count in waveSizes { ids.append((0..<count).map { _ in defer { n += 1 }; return nodeID(n) }) }
        let blockedID = ids[0][3]
        let lastID = ids[ids.count - 1][0]

        var depends: [String: [String]] = [:]
        for w in 1..<ids.count {
            for (i, id) in ids[w].enumerated() {
                if w == 1 {
                    depends[id] = released ? [gateID, ids[0][i % 3]] : [ids[0][i % 4]]
                } else if released, id == lastID {
                    depends[id] = [variant == .waiting ? gateID : blockedID]
                } else {
                    let prev = ids[w - 1].filter { $0 != lastID }
                    depends[id] = Array(Set([prev[i % prev.count]] + (i % 2 == 0 ? [prev[(i + 1) % prev.count]] : []))).sorted()
                }
            }
        }
        var needed: [String: [String]] = [:]
        for wave in ids { for id in wave { for d in depends[id] ?? [] { needed[d, default: []].append(id) } } }

        var titles = Set<String>()
        func title(_ n: Int) -> String {
            var t = "\(verbs[n % verbs.count]) \(nouns[(n / 4 + n) % nouns.count])"
            while !titles.insert(t).inserted { t += " again" }
            return t
        }

        let now = Date()
        var tasks: [WireReviewTask] = []
        var op = 0
        for (w, wave) in ids.enumerated() {
            for (i, id) in wave.enumerated() {
                let blocking = released && variant == .blocked && id == blockedID
                var status: String?
                if released {
                    status = w == 0 && (i < 3 || variant == .waiting) ? "done" : w == 0 ? "inProgress" : "blocked"
                }
                let name = id == blockedID && released ? blockedTitle : id == lastID && released ? lastTitle : title(op)
                tasks.append(WireReviewTask(
                    op: op, id: id, title: name, origin: "new", type: "task", priority: op % 3, labels: ["security"],
                    description: sentence(op, words: 34), acceptance: sentence(op + 100, words: 18),
                    alsoDrops: 0,
                    shownID: released ? id : nil, wave: w, dependsOnIDs: depends[id] ?? [], neededByIDs: needed[id] ?? [],
                    status: status, holder: status == "inProgress" ? agent : nil,
                    blocker: blocking ? WireTaskBlocker(
                        key: "blk-1", agentName: agent, summary: question, since: now.addingTimeInterval(-14 * 60),
                        fields: [WireBlockerField(id: "key", label: "Cache key", kind: "choice",
                                                  options: ["Per tenant", "Per session"])]) : nil,
                    estimateMinutes: 20 + op % 25, elapsedMinutes: status == "inProgress" ? 31 : nil,
                    actualMinutes: status == "done" ? 18 + i * 4 : nil))
                op += 1
            }
        }
        // Titles in dependsOn / neededBy are what the task screen lists.
        let titleOf = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0.title) })
        for i in tasks.indices {
            tasks[i].dependsOn = tasks[i].dependsOnIDs?.map { titleOf[$0] ?? gateTitle } ?? []
            tasks[i].neededBy = tasks[i].neededByIDs?.map { titleOf[$0] ?? gateTitle } ?? []
        }

        let spans = (0..<19).map { WireWaveSpan(wave: $0, minutes: 18 + $0 % 4 * 6) }
        let eta = WireProjectETA(minutes: 75, floorMinutes: 60, cap: 3, unestimated: 0, waitingOutside: released ? 1 : 0,
                                 etaAt: released ? now.addingTimeInterval(75 * 60) : nil, paused: released ? false : nil,
                                 currentWave: released ? 1 : nil, waveCount: 19)
        let execution = variant == .blocked ? "blocked" : variant == .waiting ? "waiting" : nil
        let review = WireReleaseReview(
            state: released ? "released" : "review", summary: "66 new tasks · 80 dependencies", canRelease: !released,
            releaseButton: "Release 66 New Tasks", confirmation: "Writes 66 new tasks.", canSendBack: !released, tasks: tasks,
            result: released ? WireReleaseResult(taskCount: 66, warnings: []) : nil,
            contextTasks: released ? [WireContextTask(id: gateID, title: gateTitle, shownID: gateID, wave: 0, status: "deferred",
                                                      neededByIDs: needed[gateID] ?? [])] : nil,
            projectETA: eta, waveSpans: spans, execution: execution)

        var detail = WireIntakeDetail(
            etag: "released-\(variant.rawValue)", project: project,
            summary: WireIntakeSummary(id: id, title: "Platform hardening", state: released ? "released" : "review",
                                       needsAttention: variant == .blocked, preset: "fullPlan", now: "Review",
                                       releasedTaskCount: released ? 66 : nil, createdAt: now.addingTimeInterval(-86_400 * 3),
                                       execution: execution, releasedTasksDone: released ? (variant == .waiting ? 4 : 3) : nil,
                                       waitingOn: variant == .waiting ? "Security S1" : nil),
            intent: sentence(7, words: 40), servedAt: now)
        detail.steer = true
        detail.review = true
        detail.blockerReply = true
        detail.reviewTag = detail.etag
        return (review, detail)
    }

    private static let verbs = ["Wire", "Index", "Cache", "Audit", "Migrate", "Validate", "Batch", "Trace", "Shard", "Retire", "Replay", "Seal"]
    private static let nouns = ["tenant records", "the deploy hook", "worker leases", "the policy graph", "audit trails",
                                "the secrets vault", "host inventory", "trigger queues", "recovery plans", "the evidence log",
                                "operator roles", "connector retries", "the quota ledger", "schema versions", "the metrics feed"]
    private static let lexicon = ["agent", "secret", "host", "deploy", "audit", "the", "and", "policy", "tenant", "record",
                                  "graph", "trigger", "worker", "session", "a", "recovery", "connector", "operator", "of", "to"]

    /// `words` words, the same for the same seed.
    static func sentence(_ seed: Int, words: Int) -> String {
        let text = (0..<words).map { lexicon[($0 * 7 + seed * 13 + $0 * $0 * seed) % lexicon.count] }.joined(separator: " ")
        return text.prefix(1).uppercased() + text.dropFirst() + "."
    }
}
