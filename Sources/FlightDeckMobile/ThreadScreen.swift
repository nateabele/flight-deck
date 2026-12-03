import FleetKit
import MarkdownUI
import SwiftUI

/// What `FlightControlModel` needs to fetch one thread's page: a separate protocol from
/// `IntakeFetching`, so a stub that never reads threads need not implement it.
@MainActor
protocol ThreadFetching: AnyObject {
    func intakeThread(_ id: UUID, threadID: UUID, since: Int?, then: @escaping (Result<WireThreadPage, FleetRequestError>) -> Void)
}

/// One thread's page as the phone has accumulated it. Threads are fetched on demand and never
/// pushed (spec §10), so the screen asks again while it is open.
@MainActor
@Observable
final class ThreadPageModel {
    private(set) var summary: WireThreadSummary?
    private(set) var turns: [WireThreadTurn] = []
    private(set) var diffs: [WirePendingDiff] = []
    /// The Mac does not list this thread (yet): a thread this phone just opened is only a queued
    /// command until ThreadRunner has read it.
    private(set) var notOnMac = false
    private(set) var failed = false
    /// When a page last came back from the Mac, on the phone's clock: how long it has been quiet.
    private(set) var lastPageAt: Date?
    /// The steps each running turn showed on the last page that carried them, by seq: a stopped
    /// turn keeps the ones it had done, though the Mac sends no steps for a turn that has ended.
    @ObservationIgnored private var seenSteps: [Int: [WireThreadStep]] = [:]
    @ObservationIgnored private let now: () -> Date
    /// Shortened only by a UI-test harness, so a silent Mac can be shown without a two-minute wait.
    @ObservationIgnored private let silenceLimit: TimeInterval

    init(now: @escaping () -> Date = Date.init, silenceLimit: TimeInterval = ThreadClock.silenceLimit) {
        self.now = now
        self.silenceLimit = silenceLimit
    }

    /// Fetched again from the first turn the Mac had not finished, so a reply that lands later
    /// replaces its empty turn.
    var since: Int? {
        if let open = turns.first(where: { $0.endedAt == nil }) { return open.seq - 1 }
        return turns.last?.seq
    }

    func apply(_ page: WireThreadPage) {
        notOnMac = false; failed = false
        lastPageAt = now()
        summary = page.thread
        var bySeq = Dictionary(uniqueKeysWithValues: turns.map { ($0.seq, $0) })
        for var t in page.turns {
            if let steps = t.steps { seenSteps[t.seq] = steps }
            else if t.stopped == true { t.steps = seenSteps[t.seq] }
            bySeq[t.seq] = t
        }
        turns = bySeq.values.sorted { $0.seq < $1.seq }
        diffs = page.diffs
    }

    func apply(_ error: FleetRequestError) {
        if case .server(code: "unknown_thread") = error { notOnMac = true; failed = false } else { failed = true }
    }

    /// The questions to answer: the newest turn's, while the thread waits on the person.
    var openQuestions: (turn: Int, questions: [WireStructuredQuestion])? {
        guard summary?.status == "needsYou", let last = turns.last, let q = last.questions, !q.isEmpty else { return nil }
        return (last.seq, q)
    }

    func diff(_ id: UUID) -> WirePendingDiff? { diffs.first { $0.id == id } }

    // MARK: - Reading the turns

    var answering: Bool { summary?.status == "answering" }

    /// The turn the agent is working on: the oldest one not ended, while the thread answers. The
    /// ones behind it (messages sent mid-turn) are queued, as ThreadRunner runs one turn at a time.
    var runningTurn: WireThreadTurn? {
        guard answering else { return nil }
        return turns.first { $0.endedAt == nil && !ThreadStyle.isDivider($0) }
    }

    func phase(_ turn: WireThreadTurn) -> ThreadTurnPhase { .of(turn, running: runningTurn?.seq) }

    /// The first message: the top card's heading. The title is the fallback for a thread whose
    /// first turn has no message of the person's.
    var firstTurn: WireThreadTurn? { turns.first { !ThreadStyle.isDivider($0) } }
    var question: String { firstTurn?.you ?? summary?.title ?? "" }

    /// The thread's agent as the Mac names it.
    var agentName: String { summary?.agentName ?? "Agent" }

    /// The steps a stopped turn keeps: the ones it finished. The one in progress when it was
    /// stopped did not complete, so it is not listed as done.
    func steps(of turn: WireThreadTurn) -> [WireThreadStep] {
        let all = turn.steps ?? []
        return ThreadTurnPhase.of(turn, running: runningTurn?.seq) == .stopped ? all.filter(\.done) : all
    }

    /// How long the Mac has been silent while the thread answers, once past `ThreadClock.silenceLimit`;
    /// nil otherwise. A page that failed to arrive does not move `lastPageAt`, so this grows.
    func silence(at date: Date) -> TimeInterval? {
        guard answering, let last = lastPageAt else { return nil }
        let quiet = date.timeIntervalSince(last)
        return quiet >= silenceLimit ? quiet : nil
    }
}

/// An ask thread: the question and what it is about, the conversation as cards, the agent's
/// proposed changes with Accept / ✗, its questions inline (P0's `StructuredQuestionForm`, answered
/// through `intake.thread.answer`) and a composer. While the agent answers its card is the one
/// status — a live timer, the steps it has taken, and Stop.
struct ThreadScreen: View {
    let intake: UUID
    let threadID: UUID
    let flightControl: FlightControlModel
    @State private var model = ThreadPageModel()
    @State private var requests = LatestRequest()
    @State private var reply = ""
    /// The turn whose questions were answered here: the form stays gone until a newer turn lands.
    @State private var answeredTurn: Int?
    @State private var openDiff: WirePendingDiff?
    /// The turn Stop was pressed on, until the Mac reports it ended (or the send failed).
    @State private var stoppingTurn: Int?

    /// `model` and `stoppingTurn` are the screen's starting state, so a render can draw a thread
    /// whose Mac has gone quiet or whose Stop is in flight without waiting for either.
    init(intake: UUID, threadID: UUID, flightControl: FlightControlModel, model: ThreadPageModel = ThreadPageModel(),
         stoppingTurn: Int? = nil) {
        self.intake = intake
        self.threadID = threadID
        self.flightControl = flightControl
        _model = State(initialValue: model)
        _stoppingTurn = State(initialValue: stoppingTurn)
    }

    private var commands: IntakeCommandModel { flightControl.commands(for: intake) }
    private var detail: WireIntakeDetail? { flightControl.detailModel(for: intake).detail }
    private var outbox: ThreadOutbox { flightControl.threadOutbox(for: intake).outbox }
    private var canAsk: Bool { ThreadGate.canAsk(detail: detail) }
    private var resolved: Bool { model.summary?.status == "resolved" }
    private var stopState: ThreadStopState {
        .of(supported: detail?.threadStop == true, canAsk: canAsk, running: model.runningTurn, stoppingTurn: stoppingTurn)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let s = model.summary { topCard(s) }
                    ForEach(model.turns, id: \.seq) { turnViews($0) }
                    pendingViews
                    if let open = model.openQuestions, answeredTurn != open.turn, canAsk {
                        StructuredQuestionForm(
                            title: "\(open.questions.count) question\(open.questions.count == 1 ? "" : "s") from the agent",
                            questions: open.questions, sending: commands.inFlight.contains(.threadAnswer(threadID, turn: open.turn))
                        ) { answers in
                            flightControl.answerThread(threadID, answers: answers, turn: open.turn, intake: intake) {
                                answeredTurn = open.turn
                                load()
                            }
                        }
                        .id("\(threadID)-\(open.turn)")
                    }
                    endActions
                    if model.notOnMac && outbox.pendingMessages(in: threadID).isEmpty {
                        Text("This thread is no longer on your Mac.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if model.failed && model.summary == nil {
                        Button("Couldn't load. Retry") { load() }
                    }
                    if let message = commands.message {
                        Text(message).font(.caption).foregroundStyle(.orange)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .onChange(of: model.turns.count) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: model.runningTurn?.steps?.count) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
        }
        .navigationTitle("Ask")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if canAsk, !resolved, model.summary != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Resolve", systemImage: "checkmark.circle") { resolve() }
                            .disabled(commands.inFlight.contains(.threadResolve(threadID)))
                    } label: {
                        Image(systemName: "ellipsis.circle").accessibilityLabel("More")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { if canAsk, !resolved { composer } }
        .sheet(item: $openDiff) { diff in
            PhoneDiffSheet(diff: diff, canDecide: PhoneDiffGutter.canDecide(diff, detail: detail,
                                                                            acceptSent: outbox.hasSentAccept(diff.id)),
                           deciding: commands.inFlight.contains(.diffDecide(diff.id, accept: true))
                               || commands.inFlight.contains(.diffDecide(diff.id, accept: false)),
                           onDecide: { accept in
                flightControl.decideDiff(diff, accept: accept, intake: intake) { openDiff = nil; load() }
            }, onOpenThread: { openDiff = nil })
        }
        .task { await poll() }
        .intakePresence(id: intake, model: flightControl.detailModel(for: intake), flightControl: flightControl)
    }

    // MARK: - Pieces

    private func topCard(_ s: WireThreadSummary) -> some View {
        ThreadTopCard(question: model.question, anchor: s.anchor, askedAt: model.firstTurn?.startedAt, status: s.status,
                      readsFilesOnly: s.readsFilesOnly == true) {
            // The reader opens at the block the thread is about: the route every other place that
            // names a block uses.
            if let block = s.anchor?.block {
                NavigationLink(value: IntakeRoute.reader(intake: intake, checkpoint: nil, block: block, changes: false)) {
                    Text("Show in plan ›").font(.caption.weight(.semibold))
                }
            }
        }
    }

    /// One turn: the person's message (the first is the top card's question), then the agent's
    /// card for it, in the state the turn is in.
    @ViewBuilder private func turnViews(_ t: WireThreadTurn) -> some View {
        let phase = model.phase(t)
        if phase == .divider {
            Text(t.reply ?? "").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        } else {
            if t.seq != model.firstTurn?.seq, let you = t.you {
                // A resolved thread answers nothing more, so a message that never ran is not "Queued".
                ThreadBubble(text: you, time: t.startedAt, queued: phase == .queued && !resolved)
            }
            if let answers = t.answers, !answers.isEmpty {
                ThreadBubble(text: "You answered " + answers.map { ($0.selected + [$0.other].compactMap { $0 }).joined(separator: ", ") }.joined(separator: " · "),
                             time: t.startedAt)
            }
            switch phase {
            case .answering: runningCard(t)
            case .stopped: stoppedCard(t)
            case .finished: agentCard(t)
            case .queued, .divider: EmptyView()
            }
        }
    }

    /// The agent's in-progress turn: one card, one status.
    private func runningCard(_ t: WireThreadTurn) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ThreadAgentHeader(name: model.agentName) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if let quiet = model.silence(at: context.date) {
                        ThreadPill(words: ThreadClock.silenceWords(quiet), tone: .silent)
                    } else {
                        ThreadPill(words: ThreadStyle.answeringPill(elapsed: ThreadClock.running(
                            since: t.startedAt, now: context.date, macOffset: flightControl.macClockOffset)), tone: .working)
                    }
                }
            }
            if let steps = t.steps, !steps.isEmpty { ThreadStepList(steps: steps) }
            // Its own row, not beside the steps: "Stopping…" widened the button and made the step
            // lines re-wrap, so the card jumped the moment Stop was pressed. An older Mac, with
            // neither steps nor Stop, leaves the header alone.
            if stopState != .hidden {
                HStack {
                    Spacer(minLength: 0)
                    ThreadStopButton(state: stopState) { stop(t.seq) }
                }
            }
        }
        .threadCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread-running-card")
    }

    private func stoppedCard(_ t: WireThreadTurn) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ThreadAgentHeader(name: model.agentName) {
                ThreadPill(words: ThreadStyle.stoppedPill(ran: ThreadClock.ran(t)), tone: .stopped)
            }
            let steps = model.steps(of: t)
            if !steps.isEmpty { ThreadStepList(steps: steps, live: false) }
        }
        .threadCard()
    }

    @ViewBuilder private func agentCard(_ t: WireThreadTurn) -> some View {
        let hasReply = !(t.reply ?? "").isEmpty
        let diffs = (t.diffs ?? []).compactMap { model.diff($0) }
        if hasReply || !t.errors.isEmpty || !diffs.isEmpty || !(t.decision ?? "").isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ThreadAgentHeader(name: model.agentName) {
                    if let end = t.endedAt { Text(ThreadClock.timeOfDay(end)).font(.caption2).foregroundStyle(.secondary) }
                }
                if let reply = t.reply, hasReply {
                    Markdown(reply).markdownTheme(TimelineMarkdown.theme).textSelection(.enabled)
                }
                if let decision = t.decision, !decision.isEmpty {
                    Label(decision, systemImage: "checkmark.seal").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(t.errors, id: \.self) { Text($0).font(.footnote).foregroundStyle(.red) }
                ForEach(diffs) { diffRow($0) }
            }
            .threadCard()
        }
    }

    /// A change the agent proposed: tapping shows the old text with the decision, as in the reader.
    private func diffRow(_ d: WirePendingDiff) -> some View {
        let decided = outbox.decision(for: d.id)
        let state = decided.map { $0 ? "accepted" : "rejected" } ?? d.state
        return Button { openDiff = d } label: {
            HStack(alignment: .top, spacing: 8) {
                Capsule().fill(state == "pending" ? Color.green : Color.secondary).frame(width: 3)
                VStack(alignment: .leading, spacing: 2) {
                    DiffText(text: d.new)
                    Text(ThreadStyle.diffWords(state)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Proposed change, \(ThreadStyle.diffWords(state)): \(DiffText.spoken(d.new))")
    }

    /// What was sent and the Mac has not shown yet, and what failed to send.
    @ViewBuilder private var pendingViews: some View {
        let pending = outbox.pendingMessages(in: threadID)
        let failed = outbox.unsent.filter { $0.threadID == threadID }
        ForEach(pending) { d in
            VStack(alignment: .trailing, spacing: 2) {
                ThreadBubble(text: d.text, time: nil)
                Text("Sent. Waiting for your Mac.").font(.caption2).foregroundStyle(.secondary)
            }
        }
        ForEach(failed) { d in
            VStack(alignment: .trailing, spacing: 4) {
                ThreadBubble(text: d.text, time: nil)
                let sending = commands.inFlight.contains(.threadSend(d.id))
                if sending { Text("Not yet sent").font(.caption2).foregroundStyle(.secondary) } else {
                    HStack(spacing: 16) {
                        Text("Not sent").font(.caption).foregroundStyle(.secondary)
                        Button { send(d) } label: { Text("Retry").font(.subheadline).frame(minHeight: 44) }
                        Button(role: .destructive) { flightControl.threadOutbox(for: intake).outbox.remove(d.id) } label: {
                            Text("Discard").font(.subheadline).frame(minHeight: 44)
                        }
                    }
                }
            }
        }
    }

    /// Once the answer is in, what the person can do with the thread: close it. (Accept / ✗ on a
    /// proposed change sit on its card above.)
    @ViewBuilder private var endActions: some View {
        if canAsk, !resolved, !model.answering, model.turns.contains(where: { model.phase($0) == .finished }) {
            Button { resolve() } label: {
                Label("Resolve", systemImage: "checkmark.circle").frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.bordered)
            .disabled(commands.inFlight.contains(.threadResolve(threadID)))
        }
    }

    /// A capsule like Messages', the send button centred in it on one line.
    private var composer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let caption = ThreadComposerCopy.caption(answering: model.answering) {
                Text(caption).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
            HStack(alignment: .bottom, spacing: 4) {
                TextField(ThreadComposerCopy.placeholder(answering: model.answering), text: $reply, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.leading, 14).padding(.vertical, 10)
                    .frame(minHeight: 44)
                Button {
                    let draft = ThreadDraft(threadID: threadID, anchor: nil, text: reply)
                    reply = ""
                    send(draft)
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)).frame(width: 44, height: 44)
                }
                .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send")
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color(.separator), lineWidth: 0.5))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: - Loading

    private func send(_ d: ThreadDraft) {
        flightControl.sendThread(d, intake: intake) { load() }
    }

    private func resolve() {
        flightControl.resolveThread(threadID, intake: intake) { load() }
    }

    /// Straight to the Mac, no confirmation: the button holds as "Stopping…" until a page says the
    /// turn is over; a failed send lets it be pressed again.
    private func stop(_ turn: Int) {
        stoppingTurn = turn
        flightControl.stopThread(threadID, turn: turn, intake: intake, onAck: { load() }, onFailure: { _ in stoppingTurn = nil })
    }

    /// Asks again while the screen is open: nothing about a thread is pushed.
    private func poll() async {
        while !Task.isCancelled {
            load()
            try? await Task.sleep(for: .seconds(model.summary?.status == "answering" ? 2 : 5))
        }
    }

    private func load() {
        let token = requests.begin()
        flightControl.thread(intake, threadID: threadID, since: model.since) { result in
            guard requests.accepts(token) else { return }
            switch result {
            case .success(let page):
                model.apply(page)
                flightControl.threadOutbox(for: intake).outbox.reconcile(thread: threadID, turns: model.turns)
                flightControl.threadOutbox(for: intake).outbox.reconcile(diffs: page.diffs)
            case .failure(let error): model.apply(error)
            }
        }
    }
}

/// Words and tones for threads, apart from SwiftUI so a test can read them.
enum ThreadStyle {
    static func statusWords(_ status: String) -> String {
        switch status {
        case "answering": "Answering"
        case "needsYou": "Needs you"
        case "stale": "Out of date"
        case "resolved": "Resolved"
        default: "Open"
        }
    }

    static func statusTone(_ status: String) -> Color {
        switch status {
        case "needsYou": .orange
        case "stale": .red
        default: .secondary
        }
    }

    static func diffWords(_ state: String) -> String {
        switch state {
        case "accepted": "Accepted"
        case "rejected": "Rejected"
        case "stale": "Out of date"
        default: "Proposed. Tap to decide."
        }
    }
}


/// The Ask sheet: what was selected, a question, Send. The thread is opened by the send.
struct AskSheet: View {
    let quote: String?
    @State var text = ""
    let onSend: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let quote { Text("“\(quote)”").font(.subheadline).italic().foregroundStyle(.secondary) }
                    else { Text("The whole plan").font(.subheadline).foregroundStyle(.secondary) }
                }
                Section {
                    TextField("Ask the agent", text: $text, axis: .vertical).lineLimit(3...8).focused($focused)
                }
            }
            .navigationTitle("Ask").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { onSend(text.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }
}
