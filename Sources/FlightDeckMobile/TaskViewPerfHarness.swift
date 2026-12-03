import FleetKit
import SwiftUI

/// The real `IntakeScreen` on a released plan the size of the largest one in use (101 tasks, 14
/// waves, ~1 KB descriptions, ~4 dependencies each), for `TaskViewScrollPerfTests` to scroll and
/// time. Generated, not recorded: a real plan's words never ship in the app. `-TaskView List`
/// opens the list instead of the map.
struct TaskViewPerfHarness: View {
    @State private var fleet = FleetModel(store: InMemoryPairedMacStore())
    @State private var stub = TaskViewPerfFetcher()
    @State private var model: IntakeDetailModel?

    var body: some View {
        NavigationStack {
            if let model {
                IntakeScreen(id: TaskViewPerfFixture.id, model: model, fleet: fleet)
            }
        }
        .onAppear {
            guard model == nil else { return }
            let review = fleet.flightControl.reviewModel(for: TaskViewPerfFixture.id)
            review.load(TaskViewPerfFixture.review)
            // A released plan opens on Now; the perf tests time the map and the list.
            let list = UserDefaults.standard.string(forKey: "TaskView") == "List"
            if list { review.taskView = .list }
            review.releasedTab = list ? .list : .map
            let detail = IntakeDetailModel(id: TaskViewPerfFixture.id, fetcher: stub)
            detail.refresh()
            model = detail
        }
    }
}

@MainActor
final class TaskViewPerfFetcher: IntakeFetching, ReviewFetching {
    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        let detail = TaskViewPerfFixture.detail
        then(.success(ifNot == detail.etag ? nil : detail))
    }
    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        then(.failure(.disconnected))
    }
    func intakeReview(_ id: UUID, then: @escaping (Result<WireReleaseReview, FleetRequestError>) -> Void) {
        then(.success(TaskViewPerfFixture.review))
    }
}

enum TaskViewPerfFixture {
    static let id = UUID(uuidString: "7A5C0000-0000-4000-8000-000000000101")!

    static let detail: WireIntakeDetail = {
        var d = WireIntakeDetail(
            etag: "perf-released", project: UUID(uuidString: "7A5C0000-0000-4000-8000-000000000001")!,
            summary: WireIntakeSummary(id: id, title: "Self-Hosted Platform With Agents", state: "released",
                                       needsAttention: false, preset: "fullPlan", now: "Review",
                                       releasedTaskCount: 101, createdAt: Date().addingTimeInterval(-86_400 * 20),
                                       execution: "blocked", releasedTasksDone: 8),
            intent: words(1_026, seed: 1), servedAt: Date())
        d.steer = true
        d.review = true
        return d
    }()

    /// Tasks per wave, as the plan this mirrors has them.
    private static let waves = [11, 10, 2, 11, 11, 6, 6, 7, 10, 7, 9, 6, 4, 1]

    static let review: WireReleaseReview = {
        var rng = SplitMix(seed: 0x7A5C)
        var ids: [[String]] = []
        var n = 0
        for count in waves {
            ids.append((0..<count).map { _ in defer { n += 1 }; return "new:t\(n)" })
        }
        var depends: [String: [String]] = [:]
        var needed: [String: [String]] = [:]
        for (w, wave) in ids.enumerated() where w > 0 {
            let earlier = ids[..<w].flatMap { $0 }
            for id in wave {
                let k = min(earlier.count, 1 + Int(rng.next() % 7))
                var chosen = Set<String>()
                chosen.insert(ids[w - 1][Int(rng.next() % UInt64(ids[w - 1].count))])
                while chosen.count < k { chosen.insert(earlier[Int(rng.next() % UInt64(earlier.count))]) }
                depends[id] = chosen.sorted()
                for d in chosen { needed[d, default: []].append(id) }
            }
        }
        let statuses = ["done", "inProgress", "blocked", "blocked", "blocked", "ready"]
        var tasks: [WireReviewTask] = []
        var op = 0
        for (w, wave) in ids.enumerated() {
            for id in wave {
                let deps = depends[id] ?? []
                let needs = needed[id] ?? []
                let status = w == 0 ? statuses[op % 2] : statuses[2 + op % 4]
                let blocker = op == 3 || op == 7
                    ? WireTaskBlocker(key: "k\(op)", agentName: "CopperDuck", summary: words(180, seed: op)) : nil
                tasks.append(WireReviewTask(
                    op: op, id: id, title: words(72, seed: op * 3 + 1), origin: "new", type: "task",
                    priority: op % 3, labels: ["security", "phase-\(w)"],
                    description: words(981, seed: op * 3 + 2), acceptance: words(315, seed: op * 3 + 3),
                    alsoDrops: needs.count, dependsOn: deps, neededBy: needs, shownID: "fieldapp-\(op)",
                    wave: w, dependsOnIDs: deps, neededByIDs: needs, status: status,
                    holder: status == "inProgress" ? "CopperDuck" : nil, blocker: blocker,
                    estimateMinutes: 25 + op % 40, elapsedMinutes: status == "inProgress" ? 12 : nil))
                op += 1
            }
        }
        return WireReleaseReview(
            state: "released", summary: "101 new tasks · 384 dependencies", canRelease: false,
            releaseButton: "Release 101 New Tasks", confirmation: "", canSendBack: false, tasks: tasks,
            result: WireReleaseResult(taskCount: 101, warnings: []), execution: "blocked")
    }()

    private static let lexicon = ["agent", "secret", "host", "deploy", "audit", "the", "and", "policy",
                                  "tenant", "record", "graph", "trigger", "worker", "session", "a",
                                  "recovery", "trellis", "connector", "operator", "evidence", "of", "to"]

    /// About `length` characters of words, the same for the same seed.
    static func words(_ length: Int, seed: Int) -> String {
        var rng = SplitMix(seed: UInt64(seed + 1))
        var out = ""
        while out.count < length {
            if !out.isEmpty { out += " " }
            out += lexicon[Int(rng.next() % UInt64(lexicon.count))]
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }

    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
