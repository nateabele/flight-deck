import FleetKit
import MarkdownUI
import SwiftUI

/// The whole plan as one scroll (spec §4.8), split with `PlanBlocks.split` — the same split the
/// Mac used to locate notes, so a note's `blockIndex` names this block.
///
/// Notes (Phase 2): when `PlanReaderStyle.notesAllowed`, selected prose gains **Note…**, a block
/// whose content selection can't note (code, lists, tables, visuals, diagrams) a note button in
/// its top-right corner, the plan a footer button, and a pending note a **Delete**.
/// Otherwise the reader is exactly Phase 1's — an older Mac never sees an `intake.*` command.
struct PlanReaderScreen: View {
    let intake: UUID
    let checkpoint: Int?
    let startBlock: Int?
    @State var changes: Bool
    let flightControl: FlightControlModel
    @State private var plan: WireIntakePlan?
    /// What the screen is showing: the `changes` value of the reply that produced `plan`, so the
    /// diff overlay never draws over a plan fetched without a diff.
    @State private var loadedChanges: Bool?
    @State private var failed = false
    @State private var requests = LatestRequest()
    @State private var openBlock: BlockNotes?
    /// The note sheet's item. Its `id` is the note's wire id, minted here, once.
    @State private var draft: NoteDraft?
    @State private var outbox = NoteOutbox()
    /// The note whose Delete / Discard is awaiting confirmation. The phone has no Undo (the Mac
    /// has), so dropping the maintainer's words always asks first.
    @State private var confirmingDelete: UUID?
    @State private var confirmingDiscard: UUID?
    /// The Ask sheet's item: what was selected, and the checkpoint it was read on.
    @State private var askTarget: AskTarget?
    @State private var openDiff: WirePendingDiff?
    @State private var openThread: UUID?

    private var commands: IntakeCommandModel { flightControl.commands(for: intake) }
    private var detailModel: IntakeDetailModel { flightControl.detailModel(for: intake) }
    private var notesAllowed: Bool { PlanReaderStyle.notesAllowed(detail: detailModel.detail, checkpoint: checkpoint) }
    /// The gate for every visual op: a Mac that does not say `visuals == true` gets plan text.
    private var visualsAllowed: Bool { PlanReaderStyle.visualsAllowed(detail: detailModel.detail) }
    /// The gate for architecture blocks: a Mac that does not say `arch == true` gets the plain code block.
    private var archAllowed: Bool { PlanReaderStyle.archAllowed(detail: detailModel.detail) }

    struct AskTarget: Identifiable {
        let id = UUID()
        let block: Int?
        let quote: String?
        let checkpoint: Int
    }

    /// Ask threads show wherever the Mac advertises them; asking also needs the head and a shaping
    /// intake, as notes do. Every op is gated on the `threads` flag (`ThreadGate`).
    private var threadsReadable: Bool { ThreadGate.canRead(detail: detailModel.detail) }
    private var askAllowed: Bool { ThreadGate.canAskInReader(detail: detailModel.detail, checkpoint: checkpoint) }
    private var threadOutbox: ThreadOutbox { flightControl.threadOutbox(for: intake).outbox }

    /// The sheet's item: a block, not one note, so every note pinned to it is reachable.
    struct BlockNotes: Identifiable {
        let id: Int
    }

    /// `outbox` is for `IntakeRenderHarness` only: an unsent or failed card is otherwise a menu,
    /// a sheet and a send away, none of which an offscreen render can press.
    init(intake: UUID, checkpoint: Int?, startBlock: Int?, changes: Bool, flightControl: FlightControlModel,
         outbox: NoteOutbox = NoteOutbox()) {
        self.intake = intake; self.checkpoint = checkpoint; self.startBlock = startBlock
        self._changes = State(initialValue: changes); self.flightControl = flightControl
        self._outbox = State(initialValue: outbox)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if failed {
                    VStack(spacing: 12) {
                        Text(changes ? "Couldn't load changes." : "Couldn't load the plan.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("Retry") { load() }.font(.subheadline)
                    }
                    .padding(40)
                } else if let plan {
                    let showDiff = changes && loadedChanges == true
                    let blocks = PlanBlocks.split(plan.markdown).blocks
                    let added = Set(showDiff ? (plan.added ?? []) : [])
                    let allNotes = outbox.listing(plan.notes)
                    let threads = threadsReadable ? threadOutbox.listing(plan.threads ?? []) : []
                    LazyVStack(alignment: .leading, spacing: PlanReaderStyle.blockSpacing) {
                        removed(after: nil, plan, show: showDiff)
                        ForEach(blocks, id: \.index) { block in
                            let notes = allNotes.filter { $0.blockIndex == block.index }
                            let unsent = outbox.unsent.filter { $0.target.block == block.index }
                            let gutter = threadsReadable
                                ? PhoneDiffGutter.apply(to: block.text, block: block.index, diffs: plan.pendingDiffs ?? [], outbox: threadOutbox)
                                : PhoneDiffGutter.BlockDiffs(text: block.text)
                            let segments = PlanReaderStyle.segments(of: gutter.text, visuals: visualsAllowed, arch: archAllowed)
                            HStack(alignment: .top, spacing: 8) {
                                if let first = gutter.bars.first {
                                    PhoneDiffBar(count: gutter.bars.count) { openDiff = first }
                                }
                                let section = plan.outline.first { $0.blockIndex == block.index }
                                VStack(alignment: .leading, spacing: PlanReaderStyle.segmentSpacing) {
                                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                                        segmentView(segment, block: block.index, plan: plan)
                                    }
                                }
                                // A heading wraps short of its graph rather than run under it: one line,
                                // not a column down the plan.
                                .padding(.trailing, PlanReaderStyle.headingInset(churn: section?.churn ?? []))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                // Floats over the passage's top-right corner: no column beside the text.
                                .overlay(alignment: .topTrailing) {
                                    passageCorner(block: block.index, section: section,
                                                  noteCount: notes.count,
                                                  noteButton: notesAllowed && PlanReaderStyle.takesNoteButton(segments), plan: plan)
                                }
                            }
                            .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(
                                    added.contains(block.index) ? Color.green.opacity(0.12)
                                    : notes.contains { !$0.consumed } || !unsent.isEmpty ? Color.yellow.opacity(0.14)
                                    : notes.isEmpty ? Color.clear : Color.yellow.opacity(0.06)))
                                .id(block.index)
                            // Full width, under the passage rather than beside its buttons: at the largest
                            // text size the column next to them is a few letters wide. Unsent notes and
                            // unsent asks alike, so a draft of either sits in the same place.
                            ForEach(unsent) { d in unsentCard(d).padding(.horizontal, 6) }
                            ForEach(gutter.loose) { d in looseDiffCard(d).padding(.horizontal, 6) }
                            ForEach(threads.filter { $0.anchor?.block == block.index }) { t in askCard(t).padding(.horizontal, 6) }
                            ForEach(unsentAsks(block: block.index)) { d in unsentAskCard(d).padding(.horizontal, 6) }
                            removed(after: block.index, plan, show: showDiff)
                        }
                        let detached = allNotes.filter { $0.blockIndex == nil && !$0.consumed && !PlanReaderStyle.isElsewhere($0, viewing: plan.checkpoint) }
                        let unsentWide = outbox.unsent.filter { $0.target.block == nil }
                        if !detached.isEmpty || !unsentWide.isEmpty {
                            Divider()
                            Text("Notes not pinned to a passage").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(detached, id: \.id) { n in noteCard(n) }
                            ForEach(unsentWide) { d in unsentCard(d) }
                        }
                        ForEach(PlanReaderStyle.otherVersions(allNotes, viewing: plan.checkpoint), id: \.checkpoint) { group in
                            Divider()
                            versionHeader(group.version, checkpoint: group.checkpoint, link: true)
                            ForEach(group.notes, id: \.id) { n in noteCard(n) }
                        }
                        let wide = threads.filter { $0.anchor?.block == nil }
                        let looseDiffs = threadsReadable ? PhoneDiffGutter.detached(plan.pendingDiffs ?? [], outbox: threadOutbox) : []
                        if !wide.isEmpty || !unsentAsks(block: nil).isEmpty || !looseDiffs.isEmpty {
                            Divider()
                            Text("Asks about the whole plan").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(looseDiffs) { d in looseDiffCard(d) }
                            ForEach(wide) { t in askCard(t) }
                            ForEach(unsentAsks(block: nil)) { d in unsentAskCard(d) }
                        }
                        if notesAllowed {
                            Divider()
                            Button { draft = NoteDraft(target: NoteDraftTarget(block: nil, quote: nil), showing: plan.checkpoint) } label: {
                                Label { Text("Add a note to the whole plan").font(.subheadline) } icon: { Image(systemName: "text.bubble") }
                                    .frame(minHeight: 44)
                            }
                        }
                        if askAllowed {
                            Button { askTarget = AskTarget(block: nil, quote: nil, checkpoint: plan.checkpoint) } label: {
                                Label { Text("Ask about the whole plan").font(.subheadline) } icon: { Image(systemName: "sparkles") }
                                    .frame(minHeight: 44)
                            }
                        }
                    }
                    .padding(16)
                    .task { if let startBlock { proxy.scrollTo(startBlock, anchor: .top) } }
                } else {
                    ProgressView().padding(40)
                }
            }
        }
        .navigationTitle(plan?.roundName ?? "Plan")
        .environment(\.visualComps, CompExportPage.allowed(detail: detailModel.detail))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Toggle(isOn: $changes) { Text("Changes") }.toggleStyle(.button).font(.footnote)
                    .accessibilityLabel("Show changes since the previous round")
            }
        }
        .safeAreaInset(edge: .bottom) { if notesAllowed { messageRow } }
        .sheet(item: $openBlock) { item in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    messageRow
                    ForEach(outbox.listing(plan?.notes ?? []).filter { $0.blockIndex == item.id }, id: \.id) { n in noteCard(n) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .presentationDetents([.medium])
        }
        .sheet(item: $draft) { d in
            NoteSheet(draft: d) { submit($0) }
        }
        .sheet(item: $askTarget) { t in
            AskSheet(quote: t.quote) { text in ask(t, text: text) }
        }
        .sheet(item: $openDiff) { diff in
            PhoneDiffSheet(diff: diff, canDecide: PhoneDiffGutter.canDecide(diff, detail: detailModel.detail,
                                                                            acceptSent: flightControl.threadOutbox(for: intake).outbox.hasSentAccept(diff.id)),
                           deciding: commands.inFlight.contains(.diffDecide(diff.id, accept: true))
                               || commands.inFlight.contains(.diffDecide(diff.id, accept: false)),
                           onDecide: { accept in
                flightControl.decideDiff(diff, accept: accept, intake: intake) { openDiff = nil; reloadHead() }
            }, onOpenThread: {
                openDiff = nil
                openThread = diff.thread
            }, serif: true)
        }
        .navigationDestination(item: $openThread) { thread in
            ThreadScreen(intake: intake, threadID: thread, flightControl: flightControl)
        }
        .task(id: changes) { load() }
        .intakePresence(id: intake, model: flightControl.detailModel(for: intake), flightControl: flightControl)
    }

    /// The way into a block's notes: its count on a solid yellow badge, as the outline shows it,
    /// small because it floats over the passage's first line. A button rather than a tap on the
    /// block: a tap gesture competes with the press that starts a text selection, and selection
    /// is what a reader of a plan needs. A real `Button`, so VoiceOver reaches it as one.
    private func notesBadge(count: Int, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            Text("\(count)")
                .font(.caption2.weight(.bold)).monospacedDigit()
                .frame(minWidth: 20, minHeight: 20).padding(.horizontal, 3)
                // Black on solid yellow: yellow on a yellow wash vanished in light mode.
                .background(Capsule().fill(Color.yellow)).foregroundStyle(.black)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PlanReaderStyle.notesLabel(count: count))
    }

    /// What floats in a passage's top-right corner, over its text rather than in a column beside
    /// it: a section heading's churn graph, with the passage's notes button and its note button
    /// under it. Each piece is drawn only when it has something to say, so most passages have no
    /// corner at all. Buttons rather than a tap on the block: a tap would compete with the press
    /// that starts a selection.
    @ViewBuilder private func passageCorner(block: Int, section: WireSection?, noteCount: Int, noteButton: Bool,
                                            plan: WireIntakePlan) -> some View {
        let churn = section?.churn ?? []
        if !churn.isEmpty || noteCount > 0 || noteButton {
            VStack(alignment: .trailing, spacing: 4) {
                // Opaque, every piece: over text, a see-through fill printed the words through it.
                if let section, !churn.isEmpty {
                    ChurnGraph(churn: churn, amber: section.diverging)
                        .padding(.horizontal, PlanReaderStyle.cornerGraphPadding).padding(.vertical, 3)
                        .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 4))
                }
                HStack(spacing: 4) {
                    if noteCount > 0 {
                        notesBadge(count: noteCount) { openBlock = BlockNotes(id: block) }
                    }
                    if noteButton {
                        Button { draft = NoteDraft(target: NoteDraftTarget(block: block, quote: nil), showing: plan.checkpoint) } label: {
                            Image(systemName: "text.bubble").font(.footnote).foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Color(uiColor: .secondarySystemBackground), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add note to this passage")
                    }
                }
            }
        }
    }

    /// The last command's failure, in words, dismissable — as on the intake screen.
    @ViewBuilder private var messageRow: some View {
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
            .background(.bar)
        }
    }

    /// Prose is selectable attributed text (the timeline's own renderer); code, lists and
    /// quotes stay MarkdownUI, which cannot be an attributed run, with system selection on; a table is
    /// its own grid (`PlanTableView`).
    /// **Note…** quotes the selection as rendered; the Mac finds it in the block's source.
    private func segmentView(_ segment: TimelineSegment, block: Int, plan: WireIntakePlan) -> some View {
        PlanSegmentView(segment: segment, actions: (notesAllowed ? [
            ProseAction(title: "Note…", systemImage: "text.bubble") { quote in
                draft = NoteDraft(target: NoteDraftTarget(block: block, quote: quote), showing: plan.checkpoint)
            },
        ] : []) + (askAllowed ? [
            ProseAction(title: "Ask…", systemImage: "sparkles") { quote in
                askTarget = AskTarget(block: block, quote: quote, checkpoint: plan.checkpoint)
            },
        ] : []), intake: intake, visuals: plan.visuals ?? [], archTasks: plan.archTasks ?? [:])
    }

    @ViewBuilder private func removed(after index: Int?, _ plan: WireIntakePlan, show: Bool) -> some View {
        if show {
            ForEach(Array((plan.removed ?? []).filter { $0.after == index }.enumerated()), id: \.offset) { _, r in
                Text(r.text).font(.system(.subheadline, design: .serif)).strikethrough().foregroundStyle(.secondary)
                    .padding(.horizontal, 6).background(RoundedRectangle(cornerRadius: 4).fill(Color.red.opacity(0.08)))
                    .accessibilityLabel("Removed: \(r.text)")
            }
        }
    }

    /// "On Draft · Round 0", opening that version's plan. A note written on another version of
    /// the plan is listed under this, with its quote: it is not lost, it is about a plan the
    /// maintainer is not reading. The head is opened as the head (`checkpoint: nil`).
    @ViewBuilder private func versionHeader(_ version: String, checkpoint target: Int, link: Bool) -> some View {
        let label = Label("On \(version)", systemImage: "pin").font(.footnote.weight(.semibold))
        if link {
            NavigationLink(value: IntakeRoute.reader(intake: intake, checkpoint: target == detailModel.detail?.headCheckpoint ? nil : target,
                                                     block: nil, changes: false)) {
                HStack { label; Spacer(); Text("Show in that version").font(.footnote); Image(systemName: "chevron.right").imageScale(.small) }
                    .frame(minHeight: 44)
            }
            .foregroundStyle(.secondary)
            .accessibilityHint("Opens the plan this note was written on")
        } else {
            label.foregroundStyle(.secondary)
        }
    }

    private func noteCard(_ n: WireNote) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let plan, PlanReaderStyle.isElsewhere(n, viewing: plan.checkpoint), let version = n.version, n.blockIndex != nil {
                // Listed under its version below when it has no block here; in a block, it says so itself.
                versionHeader(version, checkpoint: n.checkpoint ?? plan.checkpoint, link: false)
            }
            kindLabel(n)
            if let q = n.quote { Text("“\(q)”").font(.subheadline).italic().foregroundStyle(.secondary) }
            if !n.text.isEmpty { Text(n.text).font(.body) }
            if n.consumed { Text("Read by a round, so its type can't change.").font(.caption).foregroundStyle(.secondary) }
            if !n.consumed && notesAllowed {
                let deleting = commands.inFlight.contains(.removeNote(n.id))
                Button(role: .destructive) { confirmingDelete = n.id } label: {
                    Text(deleting ? "Deleting…" : "Delete").font(.subheadline).frame(minHeight: 44)
                }
                .disabled(deleting)
            }
        }
        .opacity(n.consumed ? 0.7 : 1)
        // On the card, not the screen: a card also lives in the notes sheet, and a dialog
        // attached under a presented sheet never shows.
        .confirmationDialog("Delete this note?", isPresented: confirming($confirmingDelete, n.id), titleVisibility: .visible) {
            Button("Delete Note", role: .destructive) { remove(n.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The next round won't see it.").font(.subheadline)
        }
    }

    /// The note's type: a menu while it can still change, plain words once it can't. A pending
    /// note on a Mac that predates `intake.setNoteKind` says where to change it instead.
    @ViewBuilder private func kindLabel(_ n: WireNote) -> some View {
        let name = OutlineStyle.kindName(n.kind, text: n.text)
        if NoteComposer.canRetype(n, detail: detailModel.detail) {
            retypeMenu(current: n.kind, text: n.text, name: name, busy: commands.inFlight.contains(.noteKind(n.id))) { retype(n.id, to: $0) }
        } else {
            Text(name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if !n.consumed && notesAllowed {
                Text("Change the type on your Mac.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func retypeMenu(current: String, text: String, name: String, busy: Bool,
                            choose: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(NoteComposer.retypeKinds, id: \.id) { kind in
                Button { choose(kind.id) } label: {
                    if kind.id == current { Label(kind.title, systemImage: "checkmark") } else { Text(kind.title) }
                }
                .disabled(!NoteComposer.accepts(kind: kind.id, text: text))
            }
        } label: {
            HStack(spacing: 4) {
                Text(busy ? "Changing…" : name)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
            .font(.caption.weight(.semibold))
            .frame(minHeight: 44)
        }
        .tint(.secondary)
        .disabled(busy)
        .accessibilityLabel("Note type: \(name)")
        .accessibilityHint("Change what kind of note this is")
    }

    /// A dialog's `isPresented` for one note out of the id awaiting confirmation.
    private func confirming(_ state: Binding<UUID?>, _ id: UUID) -> Binding<Bool> {
        Binding(get: { state.wrappedValue == id }, set: { if !$0 { state.wrappedValue = nil } })
    }

    /// A note this reader composed that the Mac has not acked. In flight it says so, plainly;
    /// failed (the reason is in `messageRow`), it keeps its words and offers the retry — the same
    /// note id, and after a timeout the same token, so the Mac cannot take it twice.
    private func unsentCard(_ d: NoteDraft) -> some View {
        let sending = commands.inFlight.contains(.note(d.id))
        return VStack(alignment: .leading, spacing: 6) {
            if sending {
                Text(OutlineStyle.kindName(NoteComposer.wire(kind: d.kind).kind, text: d.text))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            } else {
                // Not sent yet: the type is the draft's own, so changing it needs no Mac.
                retypeMenu(current: NoteComposer.wire(kind: d.kind).kind, text: d.text,
                           name: OutlineStyle.kindName(NoteComposer.wire(kind: d.kind).kind, text: d.text), busy: false) {
                    outbox.retype(d.id, to: $0)
                }
            }
            if let q = d.target.quote { Text("“\(q)”").font(.subheadline).italic().foregroundStyle(.secondary) }
            if !d.text.isEmpty { Text(d.text).font(.body) }
            if sending {
                Text("Not yet sent").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 16) {
                    Text("Not sent").font(.caption).foregroundStyle(.secondary)
                    Button { submit(d) } label: { Text("Retry").font(.subheadline).frame(minHeight: 44) }
                    Button(role: .destructive) { confirmingDiscard = d.id } label: {
                        Text("Discard").font(.subheadline).frame(minHeight: 44)
                    }
                }
            }
        }
        // Full width like the note cards beside it, not hugging its words.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(.secondarySystemBackground)))
        .confirmationDialog("Discard this note?", isPresented: confirming($confirmingDiscard, d.id), titleVisibility: .visible) {
            Button("Discard", role: .destructive) { outbox.remove(d.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It hasn't reached your Mac, and its words will be lost.").font(.subheadline)
        }
    }

    /// An ask thread under the passage it is about: its title and where it stands, opening the
    /// conversation. A real link, so VoiceOver reaches it as one.
    private func askCard(_ t: WireThreadSummary) -> some View {
        NavigationLink(value: IntakeRoute.thread(intake: intake, thread: t.id)) {
            VStack(alignment: .leading, spacing: 2) {
                // Wraps rather than truncating, and the status sits on its own line: a title cut to
                // "Is the drain…" means nothing.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "sparkles").imageScale(.small)
                    Text(t.title).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                }
                Text(ThreadStyle.statusWords(t.status)).font(.caption).foregroundStyle(ThreadStyle.statusTone(t.status))
                if let excerpt = t.excerpt {
                    Text(excerpt).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.green.opacity(0.08)))
        .accessibilityHint("Opens the conversation")
    }

    /// A proposed change that cannot be shown in its passage (stale, or its passage moved): the
    /// new text beside the bar, and a tap for the decision.
    private func looseDiffCard(_ d: WirePendingDiff) -> some View {
        Button { openDiff = d } label: {
            HStack(alignment: .top, spacing: 8) {
                Capsule().fill(d.state == "pending" ? Color.green : Color.orange).frame(width: 3)
                VStack(alignment: .leading, spacing: 2) {
                    DiffText(text: d.new, serif: true)
                    Text(ThreadStyle.diffWords(d.state)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .padding(8)
            // A card like the ask and note cards beside it, tinted by state, so it reads as a
            // proposal about the passage above and not as more of the plan.
            .background(RoundedRectangle(cornerRadius: 6).fill((d.state == "pending" ? Color.green : Color.orange).opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Proposed change, \(ThreadStyle.diffWords(d.state)): \(DiffText.spoken(d.new))")
    }

    /// Asks this reader composed that the Mac has not acked: in flight, or failed with a Retry.
    private func unsentAsks(block: Int?) -> [ThreadDraft] {
        guard threadsReadable else { return [] }
        return threadOutbox.unsent.filter { $0.threadID == nil && $0.anchor?.block == block }
    }

    private func unsentAskCard(_ d: ThreadDraft) -> some View {
        let sending = commands.inFlight.contains(.threadSend(d.id))
        return VStack(alignment: .leading, spacing: 6) {
            Label("Ask", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if let q = d.anchor?.quote { Text("“\(q)”").font(.subheadline).italic().foregroundStyle(.secondary) }
            Text(d.text).font(.body)
            if sending {
                Text("Not yet sent").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 16) {
                    Text("Not sent").font(.caption).foregroundStyle(.secondary)
                    Button { flightControl.sendThread(d, intake: intake) { reloadHead() } } label: {
                        Text("Retry").font(.subheadline).frame(minHeight: 44)
                    }
                    Button(role: .destructive) { flightControl.threadOutbox(for: intake).outbox.remove(d.id) } label: {
                        Text("Discard").font(.subheadline).frame(minHeight: 44)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(.secondarySystemBackground)))
    }

    /// Open a thread. The anchor is what the reader SHOWED — a block index and the selected
    /// phrase, on the checkpoint it read them on — and the Mac builds the real anchor from source.
    private func ask(_ t: AskTarget, text: String) {
        let anchor = t.block == nil && t.quote == nil ? nil : WireThreadAnchor(checkpoint: t.checkpoint, block: t.block, quote: t.quote)
        flightControl.sendThread(ThreadDraft(threadID: nil, anchor: anchor, text: text), intake: intake) { reloadHead() }
    }

    /// Send a composed note. It is listed as unsent first, so the tap changes the screen before
    /// any answer; the ack re-requests the head, which lists it (or, still queued on the Mac,
    /// the outbox keeps showing it).
    private func submit(_ d: NoteDraft) {
        draft = nil
        outbox.submit(d)
        let kind = NoteComposer.wire(kind: d.kind).kind
        commands.send(.note(d.id), command: {
            .intakeNote(id: intake, token: $0, noteID: d.id, kind: kind, text: d.text,
                        checkpoint: d.checkpoint, block: d.target.block, quote: d.target.quote)
        }, onAck: {
            outbox.acked(d.id)
            reloadHead()
        })
    }

    /// Change a pending note's type. A note still in the outbox changes there at once, so its
    /// card is right before the answer; the plan's own note changes when the head is re-requested.
    private func retype(_ noteID: UUID, to kind: String) {
        commands.send(.noteKind(noteID), command: {
            .intakeSetNoteKind(id: intake, token: $0, noteID: noteID, kind: kind)
        }, onAck: {
            outbox.retype(noteID, to: kind)
            reloadHead()
        })
    }

    private func remove(_ noteID: UUID) {
        commands.send(.removeNote(noteID), command: {
            .intakeRemoveNote(id: intake, token: $0, noteID: noteID)
        }, onAck: {
            outbox.remove(noteID)
            reloadHead()
        }, onFailure: { error in
            outbox.removeFailed(noteID, error: error)
        })
    }

    /// The head contract: after a note is added or removed, re-request the head with
    /// `checkpoint: nil` (never the cache), and the detail, whose note count moved too. Notes
    /// are only offered at the head, so this is the plan the reader was showing.
    private func reloadHead() {
        load(checkpoint: nil, refreshing: true)
        detailModel.refresh()
    }

    private func load() { load(checkpoint: checkpoint, refreshing: false) }

    /// `refreshing`: a re-request behind a plan already on screen, whose failure leaves that plan
    /// (and the outbox's notes) showing rather than replacing it with "Couldn't load".
    private func load(checkpoint: Int?, refreshing: Bool) {
        let token = requests.begin()
        let asked = changes
        if !refreshing { failed = false }
        flightControl.plan(intake, checkpoint: checkpoint, changes: asked) { result in
            guard requests.accepts(token) else { return }
            switch result {
            case .success(let p):
                plan = p; loadedChanges = asked; outbox.reconcile(with: p.notes)
                let threadBox = flightControl.threadOutbox(for: intake)
                threadBox.outbox.reconcile(threads: p.threads ?? [])
                threadBox.outbox.reconcile(diffs: p.pendingDiffs ?? [])
            case .failure: if !refreshing || plan == nil { failed = true }
            }
        }
    }
}

/// One segment of a plan block as the reader draws it: prose and tables in the plan's reading
/// serif, code in the terminal's monospace.
struct PlanSegmentView: View {
    let segment: TimelineSegment
    var actions: [ProseAction] = []
    /// For a `.visual` segment: the intake it belongs to and the Mac's list of that plan's visuals.
    var intake: UUID?
    var visuals: [WireVisualRef] = []
    /// For an `.arch` segment: the tasks citing each entry, by key, for its chips (`WireIntakePlan.archTasks`).
    var archTasks: [String: [String]] = [:]

    var body: some View {
        switch segment {
        case .prose(let text):
            SelectableProseView(markdown: text, actions: actions, serif: true)
        case .code(let language, let text):
            Markdown(TimelineSegment.fenced(language: language, text))
                .markdownTheme(TimelineMarkdown.theme).textSelection(.enabled)
        case .richBlock(let text):
            RichBlockView(text: text, serif: true).textSelection(.enabled)
        case .visual(let id, let caption):
            if let intake {
                VisualBlockCard(intake: intake, id: id, caption: caption, ref: visuals.first { $0.id == id })
            } else {
                Text(caption).font(.callout).foregroundStyle(.secondary)
            }
        case .arch(let body):
            ArchBlockCard(body: body, archTasks: archTasks)
        case .diagram(let diagram):
            DiagramBlockCard(diagram: diagram)
        }
    }
}

/// What the plan reader draws for a block, decided apart from SwiftUI so it can be tested.
/// Follows `TimelineStyle`: the timeline's segmenter is the one place that knows what an
/// attributed run can express.
enum PlanReaderStyle {
    /// Between one block and the next, and between the segments inside a block.
    static let blockSpacing: CGFloat = 14
    static let segmentSpacing: CGFloat = 8

    /// A block's segments: `.prose` becomes selectable text, the rest stays MarkdownUI.
    ///
    /// `visuals` is the gate (`visualsAllowed`): closed, an `fd-visual` fence is the plain code
    /// block old plans showed; open, it is a `.visual` segment.
    /// Inline diagrams are always drawn: the phone draws them itself from the bundled, hash-checked
    /// library, so no Mac has to say it serves them.
    static func segments(of blockText: String, visuals: Bool = false, arch: Bool = false) -> [TimelineSegment] {
        TimelineSegmenter.segments(of: blockText, visuals: visuals, arch: arch, diagrams: true)
    }

    /// Whether a block gets the corner note button: only when part of it is something other than
    /// prose. Prose takes a note from its selection menu (**Note…**); code, lists, quotes, tables,
    /// visuals, diagrams and architecture blocks have no such menu, so the button is their way in.
    static func takesNoteButton(_ segments: [TimelineSegment]) -> Bool {
        segments.contains { if case .prose = $0 { false } else { true } }
    }

    /// The churn graph's padding inside its corner backing.
    static let cornerGraphPadding: CGFloat = 4

    /// How far a section heading's text stops short of the trailing edge so its corner graph never
    /// covers a word: the graph (`ChurnGraph`: 4 pt bars, 2 pt apart), its backing and a gap. 0 for
    /// a block with no graph, which is every block but a heading with churn.
    static func headingInset(churn: [Int]) -> CGFloat {
        guard !churn.isEmpty else { return 0 }
        return CGFloat(churn.count * 4 + (churn.count - 1) * 2) + 2 * cornerGraphPadding + 6
    }

    /// Whether the reader draws `fd-arch` fences as the architecture viewer: only a Mac whose detail
    /// says `arch == true`. An older Mac leaves the fence a code block.
    static func archAllowed(detail: WireIntakeDetail?) -> Bool { detail?.arch == true }

    /// Whether the reader draws visual blocks and fetches their bytes: only a Mac whose detail
    /// says `visuals == true`. An older Mac, or this one until V4, never receives an
    /// `intake.visual.fetch` it would answer by dropping the socket.
    static func visualsAllowed(detail: WireIntakeDetail?) -> Bool { detail?.visuals == true }

    /// Whether the reader offers notes: the intake must take them (`NoteComposer.notesAllowed`)
    /// and the reader must be on the head (`checkpoint == nil`, which is how every route opens
    /// the head). After a note lands the reader re-requests the head (the Phase-1 cache
    /// contract), which on an older round would swap its text for the current plan under the maintainer's
    /// thumb; and a note is for the next round, which refines the head.
    static func notesAllowed(detail: WireIntakeDetail?, checkpoint: Int?) -> Bool {
        checkpoint == nil && NoteComposer.notesAllowed(detail: detail)
    }

    /// Whether `note` was written on a version of the plan other than the checkpoint shown. A
    /// note from a Mac that predates pinning names no version and is never elsewhere.
    static func isElsewhere(_ note: WireNote, viewing checkpoint: Int) -> Bool {
        note.checkpoint.map { $0 != checkpoint } ?? false
    }

    /// One version's notes under its name.
    struct VersionGroup: Equatable {
        let checkpoint: Int
        let version: String
        let notes: [WireNote]
    }

    /// The notes written on other versions that have no block in the plan shown, grouped by
    /// version, the latest first; each group keeps its notes in the order the Mac listed them.
    /// A version the Mac did not name is called "an earlier version".
    static func otherVersions(_ notes: [WireNote], viewing checkpoint: Int) -> [VersionGroup] {
        let elsewhere = notes.filter { isElsewhere($0, viewing: checkpoint) && $0.blockIndex == nil && $0.quote != nil }
        return Dictionary(grouping: elsewhere) { $0.checkpoint ?? 0 }
            .map { VersionGroup(checkpoint: $0.key, version: $0.value.lazy.compactMap(\.version).first ?? "an earlier version", notes: $0.value) }
            .sorted { $0.checkpoint > $1.checkpoint }
    }

    /// The notes button's text and accessibility label.
    static func notesLabel(count: Int) -> String { "\(count) note\(count == 1 ? "" : "s")" }
}
