import FleetKit
import SwiftUI

/// One intake (spec §4.3–§4.5), read-only in Phase 1.
struct IntakeScreen: View {
    let id: UUID
    let model: IntakeDetailModel
    let fleet: FleetModel
    @State private var confirmingStop = false
    /// The fidelity a tap picked, held until the confirmation answers: it starts paid rounds.
    @State private var confirmingFidelity: FidelityOption?
    private var commands: IntakeCommandModel { fleet.flightControl.commands(for: id) }
    private var answerForm: AnswerFormModel { fleet.flightControl.answerForm(for: id) }
    private var review: IntakeReviewModel { fleet.flightControl.reviewModel(for: id) }
    /// After a review command's ack: the detail (its state may have moved) and the review.
    private func refreshReview() { model.refresh(); review.refresh() }
    private var frozenAt: Date? { if case .lost = fleet.state { return fleet.lastLive }; return nil }

    var body: some View {
        Group {
            if model.gone {
                ContentUnavailableView("This intake is no longer on your Mac", systemImage: "airplane.departure")
            } else if let detail = model.detail {
                content(detail)
            } else if model.failure != nil {
                // A first fetch that failed for any other reason would otherwise spin forever.
                // The raw error is not shown: it names wire codes, not anything to do.
                VStack(spacing: 12) {
                    Text("Couldn't load this intake.").font(.subheadline).foregroundStyle(.secondary)
                    Button { model.refresh() } label: { Text("Retry").font(.subheadline) }
                }
            } else if model.awaitingCreation {
                // Opened before the Mac has the intake: Triage pushed this screen as it sent the
                // create. A refusal pops it again, so this only ever waits.
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Sending to your Mac…").font(.subheadline).foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(model.detail?.summary.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let s = model.detail?.summary {
                    VStack(spacing: 0) {
                        Text(s.title).font(.headline).lineLimit(1)
                        Text([IntakeRowStyle.presetName(s.preset), IntakeRowStyle.stateWord(s)].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .intakePresence(id: id, model: model, flightControl: fleet.flightControl)
        .onChange(of: model.detail) { _, detail in
            answerForm.observe(detail)
            review.observe(detail)
        }
        // The form model outlives the screen (one per intake), and `onChange` never fires for the
        // value a pushed screen first shows: a round that moved on while the screen was popped
        // left "Sending…" up for good. Settle the marker against the detail on every appearance.
        .onAppear {
            answerForm.observe(model.detail)
            review.observe(model.detail)
        }
    }

    @ViewBuilder private func content(_ d: WireIntakeDetail) -> some View {
        VStack(spacing: 0) {
            let strip = BoardStripModel(detail: d)
            BoardStrip(
                model: strip, offset: model.macClockOffset, frozenAt: frozenAt,
                onDot: { checkpoint in fleet.path.append(IntakeRoute.round(intake: id, checkpoint: checkpoint)) },
                keys: TransportKeys.keys(detail: d, inFlight: commands.inFlight),
                onKey: { key in
                    if key == "stop" { confirmingStop = true } else { tape(key) }
                },
                onDefault: { mode in
                    commands.send(.defaultPlay(mode), command: { .intakeDefaultPlay(id: id, token: $0, mode: mode) },
                                  onAck: { model.refresh() })
                })
            .padding(.bottom, 4)
            if let halt = HaltPanelModel.make(detail: d, inFlight: commands.inFlight, live: frozenAt == nil, drafts: model.roundDrafts) {
                HaltPanel(model: halt, offset: model.macClockOffset, frozenAt: frozenAt) { haltAction($0, detail: d) }
                    .padding(.bottom, 6)
            }
            if let message = commands.message {
                HStack(alignment: .firstTextBaseline) {
                    Text(message).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button { commands.clearMessage() } label: {
                        Image(systemName: "xmark").font(.caption).frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 16)
            }
            // The clock ticks the agent rows only, which are all that read it: around the whole
            // list it re-ran every section's body once a second, a released plan's 101 tasks too.
            List {
                sections(for: d, clock: ClockSchedule(since: strip.clockSince, offset: model.macClockOffset,
                                                      frozenAt: frozenAt, idle: strip.idle))
            }
            .opacity(frozenAt == nil ? 1 : 0.5)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReviewReleaseBar(model: review, commands: commands, live: frozenAt == nil)
        }
        .reviewPresentations(model: review, commands: commands, canReply: d.blockerReply == true, refresh: refreshReview)
        .confirmationDialog(
            confirmingFidelity.map { FidelityChooser.confirmation(for: $0).title } ?? "", isPresented: fidelityConfirmation,
            titleVisibility: .visible, presenting: confirmingFidelity
        ) { option in
            Button(FidelityChooser.confirmation(for: option).button) { choose(option.preset) }
            Button("Cancel", role: .cancel) {}
        } message: { option in
            Text(FidelityChooser.confirmation(for: option).message).font(.subheadline)
        }
        .confirmationDialog(
            TransportKeys.stopConfirmation(detail: d).title, isPresented: $confirmingStop, titleVisibility: .visible
        ) {
            Button("Stop Run", role: .destructive) { tape("stop") }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(TransportKeys.stopConfirmation(detail: d).message).font(.subheadline)
        }
    }

    private var fidelityConfirmation: Binding<Bool> {
        Binding(get: { confirmingFidelity != nil }, set: { if !$0 { confirmingFidelity = nil } })
    }

    /// A fidelity whose rounds the phone edited starts with the edit (`intake.start`); any other
    /// starts the stock config, as it always did.
    private func choose(_ preset: String) {
        if let draft = model.roundDrafts[preset], RoundEditing.differs(draft) {
            commands.send(.choose(preset),
                          command: { .intakeStart(id: id, token: $0, preset: preset, config: draft.config, base: draft.base) },
                          onAck: { model.roundDrafts[preset] = nil; model.refresh() },
                          // The stock rounds moved under the edit: what it was made from is gone.
                          onFailure: { error in
                              if case .server(code: "rounds_changed")? = error { model.roundDrafts[preset] = nil; model.refresh() }
                          })
            return
        }
        commands.send(.choose(preset), command: { .intakeChoose(id: id, token: $0, preset: preset) },
                      onAck: { model.refresh() })
    }

    @ViewBuilder private func fidelityRow(_ option: FidelityOption, live: Bool, busy: Bool) -> some View {
        HStack {
            Button { confirmingFidelity = option } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(option.name).font(.subheadline)
                        if option.recommended { Text("Recommended").font(.caption).foregroundStyle(Color.accentColor) }
                        if option.edited { Text("Edited").font(.caption).foregroundStyle(.secondary) }
                    }
                    Text(option.summary).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .disabled(!live || busy)
            if option.hasRounds {
                Button { fleet.path.append(IntakeRoute.rounds(intake: id, preset: option.preset)) } label: {
                    Image(systemName: "info.circle").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Rounds for \(option.name)")
            }
        }
        .buttonStyle(.borderless)
    }

    private func haltAction(_ action: HaltAction, detail d: WireIntakeDetail) {
        switch action {
        case .retry: commands.retry { model.refresh() }
        case .toReview: tape("toReview")
        case .resume: tape(HaltPanelModel.resumeKey(d))
        case .retryOther:
            model.retryAfterSave = true
            fleet.path.append(IntakeRoute.rounds(intake: id, preset: nil))
        }
    }

    private func tape(_ command: String, stage: String? = nil) {
        commands.send(.tape(command), command: { .intakeTape(id: id, token: $0, command: command, stage: stage) },
                      onAck: { model.refresh() })
    }

    @ViewBuilder private func roundsHeader(_ d: WireIntakeDetail) -> some View {
        if let control = RoundsControlModel.make(detail: d, inFlight: commands.inFlight) {
            let live = frozenAt == nil
            HStack(spacing: 0) {
                Text("Rounds · \(control.title)").font(.footnote)
                Spacer()
                Button { tape("trim", stage: control.stage) } label: {
                    Image(systemName: "minus").font(.subheadline).frame(minWidth: 44, minHeight: 44)
                }
                .disabled(!control.canTrim || !live)
                .accessibilityLabel("Remove a \(control.stage) round")
                Button { tape("extend", stage: control.stage) } label: {
                    Image(systemName: "plus").font(.subheadline).frame(minWidth: 44, minHeight: 44)
                }
                .disabled(!control.canExtend || !live)
                .accessibilityLabel("Add another \(control.stage) round")
            }
            .buttonStyle(.borderless)
        } else {
            Text("Rounds").font(.footnote)
        }
    }

    @ViewBuilder private func sections(for d: WireIntakeDetail, clock: ClockSchedule) -> some View {
        if let open = AnswerFormModel.openRound(d) {
            let form = answerForm
            StructuredQuestionForm(
                title: open.title, questions: open.questions, initial: form.initialAnswers(open),
                sending: form.sending(open, inFlight: commands.inFlight), enabled: frozenAt == nil,
                onChange: { form.keep($0, for: open) }
            ) { answers in form.send(answers, for: open, via: commands, refresh: { model.refresh() }) }
            .id(form.identity(open))
        } else if let open = d.questions?.open {
            Section("Round \(d.questions!.answered.count + 1) · \(open.count) question\(open.count == 1 ? "" : "s")") {
                ForEach(Array(open.enumerated()), id: \.offset) { i, q in
                    Text("\(i + 1). \(q)").font(.subheadline)
                }
                Text("Answer on your Mac for now.").font(.caption).foregroundStyle(.secondary)
            }
        }
        if let answered = d.questions?.answered, !answered.isEmpty {
            Section {
                NavigationLink(value: IntakeRoute.clarifications(id)) {
                    Text("✓ Clarifications · \(answered.count) round\(answered.count == 1 ? "" : "s")").font(.subheadline)
                }
            }
        }
        if let choice = d.choice {
            Section("Fidelity") {
                if let rec = IntakeRowStyle.presetName(choice.recommended) {
                    Text("Recommended: \(rec).").font(.subheadline.weight(.semibold))
                }
                if let reason = choice.reason { Text(reason).font(.subheadline).foregroundStyle(.secondary) }
                if let rounds = choice.roundsSummary { Text(rounds).font(.caption).foregroundStyle(.secondary) }
                if let options = FidelityChooser.options(detail: d, drafts: model.roundDrafts) {
                    let busy = options.contains { commands.inFlight.contains(.choose($0.preset)) }
                    ForEach(options) { fidelityRow($0, live: frozenAt == nil, busy: busy) }
                } else {
                    Text("Choose fidelity and start on your Mac for now.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if d.review == true, IntakeReviewModel.states.contains(d.summary.state) {
            IntakeReviewSections(intake: id, detail: d, model: review, commands: commands, flightControl: fleet.flightControl,
                                 live: frozenAt == nil,
                                 refresh: refreshReview,
                                 branch: IntakeBranchLines(intake: id, fleet: fleet, landingNeedsYou: d.summary.landingNeedsYou,
                                                           offset: model.macClockOffset, frozenAt: frozenAt),
                                 open: { fleet.path.append(IntakeRoute.reviewTask(intake: id, task: $0)) })
        } else if d.summary.state == "review" {
            Section { Text("Review and release on your Mac for now.").font(.subheadline) }
        }
        if let failure = d.failure {
            Section("Failure") {
                Text(failure.reason).font(.subheadline).foregroundStyle(.red)
                if let output = failure.output {
                    DisclosureGroup("Show output") { Text(output).font(.caption.monospaced()).textSelection(.enabled) }
                        .font(.subheadline)
                }
            }
        }
        if d.roundConfig != nil {
            Section {
                NavigationLink(value: IntakeRoute.rounds(intake: id, preset: nil)) {
                    HStack {
                        Text("Rounds").font(.subheadline)
                        Spacer()
                        if d.roundConfig?.customized == true { Text("customized").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
        if !d.agents.isEmpty {
            let done = d.agents.filter(AgentRowStyle.finished).count
            Section("Agents · \(done) of \(d.agents.count) done") {
                ForEach(d.agents, id: \.id) { agent in
                    TimelineView(clock) { context in
                        AgentRow(agent: agent, now: (frozenAt ?? context.date).addingTimeInterval(model.macClockOffset))
                    }
                }
            }
        }
        if !d.rounds.isEmpty {
            Section {
                ForEach(d.rounds, id: \.checkpoint) { r in
                    NavigationLink(value: IntakeRoute.round(intake: id, checkpoint: r.checkpoint)) {
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.name).font(.subheadline)
                                roundFactText(r).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Text(RoundFacts(r).time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { roundsHeader(d) }
        }
        // From review on, the plan is the task switch's Plan view: no second row for it down here.
        if d.headCheckpoint != nil, !(d.review == true && IntakeReviewModel.states.contains(d.summary.state)) {
            Section {
                NavigationLink(value: IntakeRoute.plan(intake: id, checkpoint: nil)) {
                    HStack {
                        Text("Plan").font(.subheadline).foregroundStyle(Color.accentColor)
                        Spacer()
                        if d.pendingNotes > 0 { Text("\(d.pendingNotes) note\(d.pendingNotes == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    static func roundFact(_ r: WireRound) -> String {
        if let v = r.verdicts, let c = r.changeCount { return "\(c) changes · agreed \(v.agreed) · somewhat \(v.somewhat) · declined \(v.declined)" }
        if r.linesAdded > 0 || r.linesRemoved > 0 { return "+\(r.linesAdded) −\(r.linesRemoved)" }
        return ""
    }

    /// Whether the fact line carries "fell back ⇄" — only beside line counts or alone, as before.
    static func fellBack(_ r: WireRound) -> Bool {
        r.outcome == "fallback" && !(r.verdicts != nil && r.changeCount != nil)
    }

    /// The fallback fragment is amber (spec §3: fallback is an exception), as it is in round
    /// detail; the rest of the line stays secondary.
    private func roundFactText(_ r: WireRound) -> Text {
        let base = Self.roundFact(r)
        guard Self.fellBack(r) else { return Text(base) }
        let fragment = Text("fell back ⇄").foregroundStyle(.orange)
        return base.isEmpty ? fragment : Text("\(base) · \(fragment)")
    }
}
