import FleetKit
import SwiftUI

/// The real `ThreadScreen` in a `NavigationStack`, over a stub that behaves like a live Mac: a
/// thread whose second turn is running (steps arrive, Stop ends it, a message sent meanwhile is
/// queued and answered once the turn is over). For `AskThreadUITests`; generated content only.
///
/// `-AskThread older` is a Mac that predates steps and Stop; `-AskThread silent` is one that
/// stops answering pages after the first, with `-AskSilenceLimit <seconds>` shortening the
/// phone's two minutes so the amber state shows in a test's time.
struct AskThreadHarness: View {
    @State private var stub: AskThreadStub
    @State private var flightControl: FlightControlModel
    @State private var page: ThreadPageModel

    init() {
        let variant = UserDefaults.standard.string(forKey: "AskThread") ?? "live"
        let limit = UserDefaults.standard.double(forKey: "AskSilenceLimit")
        let stub = AskThreadStub(variant: variant)
        _stub = State(initialValue: stub)
        _flightControl = State(initialValue: FlightControlModel(fetcher: stub, commander: stub))
        _page = State(initialValue: limit > 0 ? ThreadPageModel(silenceLimit: limit) : ThreadPageModel())
    }

    var body: some View {
        NavigationStack {
            ThreadScreen(intake: AskThreadStub.intake, threadID: AskThreadStub.thread, flightControl: flightControl, model: page)
                .navigationDestination(for: IntakeRoute.self) { route in
                    if case .reader(let intake, let checkpoint, let block, let changes) = route {
                        PlanReaderScreen(intake: intake, checkpoint: checkpoint, startBlock: block, changes: changes,
                                         flightControl: flightControl)
                    }
                }
        }
        .onAppear { stub.start() }
    }
}

@MainActor
final class AskThreadStub: IntakeFetching, ThreadFetching, IntakeCommanding {
    static let intake = UUID(uuidString: "A5C00000-0000-4000-8000-000000000001")!
    static let thread = UUID(uuidString: "A5C00000-0000-4000-8000-000000000002")!

    private let older: Bool
    private let silent: Bool
    private var status = "answering"
    private var turns: [WireThreadTurn]
    private var steps: [WireThreadStep]
    private var served = 0
    private var runningTurnSeq = 2
    private var runningSince = Date()
    private var lastStep = Date()
    private var ticker: Task<Void, Never>?

    private static let labels = ["Read capacity table", "Searched for “idle timeout”", "Read queue notes",
                                 "Searched for “warm pool”", "Read cost summary", "Read rollout section"]

    init(variant: String) {
        older = variant == "older"
        silent = variant == "silent"
        let now = Date()
        turns = [
            WireThreadTurn(seq: 1, messageID: UUID().uuidString,
                           you: "Why does each tenant get its own worker pool instead of sharing one?",
                           reply: "A shared pool lets one busy tenant starve the others. Separate pools keep each tenant's latency steady, at the cost of some idle capacity.",
                           decision: "No change to the plan is needed.", checkpoint: 1,
                           startedAt: now.addingTimeInterval(-600), endedAt: now.addingTimeInterval(-560)),
            WireThreadTurn(seq: 2, messageID: UUID().uuidString, you: "Could the pools shrink to zero when idle?",
                           checkpoint: 1, startedAt: now.addingTimeInterval(-210)),
        ]
        steps = [WireThreadStep(label: "Read PLAN.md", done: true),
                 WireThreadStep(label: "Searched for “worker pool”", done: true),
                 WireThreadStep(label: "Read scheduler notes", done: true),
                 WireThreadStep(label: "Reading the autoscaling section", done: false)]
    }

    /// Steps arrive and queued turns run as long as the screen is up.
    func start() {
        guard ticker == nil else { return }
        runningSince = Date(); lastStep = Date()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                self?.tick()
            }
        }
    }

    private var running: WireThreadTurn? { turns.first { $0.endedAt == nil } }

    private func tick() {
        guard let turn = running else { return }
        if turn.seq != runningTurnSeq { runningTurnSeq = turn.seq; runningSince = Date(); lastStep = Date(); steps = [] }
        if turn.seq > 2, Date().timeIntervalSince(runningSince) >= 4 {
            end(turn.seq, reply: "Yes. An idle pool can shrink to zero and start again on the next job, which adds a short cold start.", stopped: false)
        } else if Date().timeIntervalSince(lastStep) >= 2, steps.count < 9 {
            lastStep = Date()
            if var last = steps.popLast() { last.done = true; steps.append(last) }
            steps.append(WireThreadStep(label: Self.labels[steps.count % Self.labels.count], done: false))
        }
    }

    private func end(_ seq: Int, reply: String?, stopped: Bool) {
        guard let i = turns.firstIndex(where: { $0.seq == seq }) else { return }
        turns[i].endedAt = Date()
        turns[i].reply = reply
        turns[i].stopped = stopped ? true : nil
        if running == nil { status = "open" }
    }

    // MARK: IntakeFetching

    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        var d = WireIntakeDetail(
            etag: "ask-thread", project: UUID(uuidString: "A5C00000-0000-4000-8000-0000000000F0")!,
            summary: WireIntakeSummary(id: Self.intake, title: "Worker pools", state: "shaping", needsAttention: false,
                                       createdAt: Date().addingTimeInterval(-3_600)),
            intent: "Plan how work is spread over workers.", servedAt: Date())
        d.steer = true
        d.threads = true
        d.threadStop = older ? nil : true
        then(.success(d))
    }

    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        then(.failure(.disconnected))
    }

    // MARK: ThreadFetching

    func intakeThread(_ id: UUID, threadID: UUID, since: Int?, then: @escaping (Result<WireThreadPage, FleetRequestError>) -> Void) {
        served += 1
        if silent, served > 1 { return then(.failure(.disconnected)) }
        let live = running
        let sent = turns.filter { $0.seq > (since ?? 0) }.map { turn -> WireThreadTurn in
            var t = turn
            if !older, turn.seq == live?.seq, turn.endedAt == nil { t.steps = steps }
            return t
        }
        let summary = WireThreadSummary(
            id: Self.thread, title: "Could the pools shrink to zero when idle?",
            anchor: WireThreadAnchor(checkpoint: 1, block: 3, quote: "Each tenant gets its own worker pool", section: "## Scheduling"),
            status: status, counts: WireThreadCounts(turns: turns.count), agentName: "Claude")
        then(.success(WireThreadPage(thread: summary, turns: sent)))
    }

    // MARK: IntakeCommanding

    func sendIntake(_ command: FleetCommand, then: @escaping (Result<Void, FleetRequestError>) -> Void) {
        switch command {
        case .intakeThreadStop:
            then(.success(()))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, let turn = self.running else { return }
                self.end(turn.seq, reply: nil, stopped: true)
            }
        case .intakeThreadSend(_, let token, _, _, let text):
            turns.append(WireThreadTurn(seq: (turns.last?.seq ?? 0) + 1, messageID: token.uuidString, you: text,
                                        checkpoint: 1, startedAt: Date()))
            status = "answering"
            then(.success(()))
        case .intakeThreadResolve:
            status = "resolved"
            then(.success(()))
        default:
            then(.success(()))
        }
    }
}
