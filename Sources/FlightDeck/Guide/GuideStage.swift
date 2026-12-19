import FleetKit
import Foundation
import GuideKit

// The stage: the panel beside a guided tab's terminal. This is its model. It shows what the conversation
// has produced and offers the next things to say; the conversation itself stays in the terminal.
// Contract: docs/superpowers/specs/2026-12-15-new-project-stage.md.

/// One per guided tab. Get it from `SessionStore.guideStages`.
///
/// It is told when something is sent and what the agent changes. Everything else it looks at, on the
/// app's own half-second beat: the tab's status, the prompt, the brief. Nothing here keeps a timer.
@MainActor
final class GuideStage: ObservableObject {
    enum Turn: Equatable {
        /// The agent has finished and waits for the person.
        case theirs
        /// The agent is busy, or a message is on its way to it (`saying`, when it was a key's).
        case working
        /// The person has text of their own in the prompt. The keys stay, dimmed: "Press Return to send yours."
        case typing
        /// The terminal shows a dialog. `keys` are its choices. With no keys Flight Deck cannot read it:
        /// "Claude is asking you something in the terminal."
        case dialog
    }

    enum Approval: Equatable {
        case notReady
        /// Waiting for "Looks right": the plan is whole, or its agent asks.
        case ready(digest: String)
        case approved
        /// Edited after it was approved. `changes` says how.
        case changed(digest: String)
    }

    /// Why the last turn has no answer in it.
    enum Trouble: Equatable { case signedOut, failed }

    /// One part of the plan that is not what was approved: `before` holds the approved words. Either
    /// `isEmpty` where that side does not have the part. The product's name is one, with the id "name".
    typealias Change = Plan.Change

    let tab: UUID

    /// The product's name, or nil while it has none.
    @Published private(set) var name: String?
    /// Always the five sections in order, empty ones included, then anything else the brief holds
    /// (`kind == .other`). **Draw every one of them**: an approval covers the whole file.
    @Published private(set) var plan: [GuideKit.PlanSection] = Plan.empty.sections
    @Published private(set) var keys: [GuideKey] = []
    @Published private(set) var turn: Turn = .working
    /// The sentence of the key just pressed, until the agent starts on it.
    @Published private(set) var saying: String?
    /// Set while it is the person's turn only because the agent could not take its own. "What's next?" was
    /// offered then, and every press failed again in a second.
    @Published private(set) var trouble: Trouble?
    /// Keys have just appeared and take no press yet. Only for how they look: `press` checks by itself.
    @Published private(set) var isSettling = false
    @Published private(set) var product: URL?
    struct Document: Hashable {
        let url: URL
        /// What a page may load files from.
        let scope: URL
        /// Once more for the same file is a changed file.
        let showing: Int
    }
    /// A file over the plan or the product.
    @Published private(set) var document: Document?

    /// How often the agent has said to show it. The same address once more is a changed page.
    @Published private(set) var showings = 0
    /// What is being built now. A turn that ends, or a product to look at, ends it.
    @Published private(set) var building: String?
    @Published private(set) var approval: Approval = .notReady
    /// What an amendment changed. Empty unless `approval` is `.changed`, and also when the approved text
    /// was not kept.
    @Published private(set) var changes: [Change] = []
    /// Whether the approved text is at hand, so "Keep the old plan" can be offered.
    @Published private(set) var canKeepOldPlan = false
    /// The brief card's own rules (held for a second, read to its end) for the text on the stage, or nil
    /// when there is nothing to approve. The view calls `appeared()` once the plan is on screen,
    /// `disappeared()` when it goes, and `reachedEnd(of:)` when its end has been on screen, with this
    /// text's digest. It enables the approve button on `canConfirm`. New text starts over by itself.
    /// `shown.notice` is a sentence to show.
    @Published private(set) var reading: BriefCardState?

    /// Whether there is a turn to stop: not while the agent starts up, nor for a message it has not begun on.
    @Published private(set) var canStop = false
    /// The person pressed Stop: on its way until the turn ends, and then what that turn was.
    @Published private(set) var isStopped = false

    /// The files they have brought.
    let cargo: StageCargo

    private let seams: GuideStageSeams?
    private let hold: Duration
    private let now: () -> Date
    private let pause: () async -> Void

    /// `hold` is how long new text waits before it can be answered, and `pause` the wait between a turn's
    /// end and reading its reply, which some agents write down a moment later.
    init(tab: UUID, seams: GuideStageSeams? = nil, cargo: StageCargo? = nil, hold: Duration = .seconds(1), now: @escaping () -> Date = Date.init,
         pause: @escaping () async -> Void = { try? await Task.sleep(for: .milliseconds(400)) }) {
        self.tab = tab
        self.seams = seams
        self.cargo = cargo ?? StageCargo()
        self.hold = hold
        self.now = now
        self.pause = pause
    }

    // MARK: What the person does

    /// Types the key's sentence and sends it, or answers the dialog with it. Nothing while the keys
    /// settle, over the person's own text, or for a key that is not up any more.
    func press(_ key: GuideKey) {
        guard keys.contains(key), now().timeIntervalSince(keysCameUp) >= Self.settling else { return }
        switch turn {
        case .theirs: say(key.says)
        case .dialog:
            guard let dialog, let choice = choices.first(where: { $0.key == key }),
                  seams?.answer(dialog, choice.answer, in: tab) == true else { return }
            answered = (dialog.callID, now())
            put([])
            turn = .working
        case .working, .typing: return
        }
    }

    /// Stops the turn, as the agent's own stop key in the terminal does.
    ///
    /// Once, until the turn is seen to end: the status is half a second behind, and a second Escape would
    /// reach the prompt, where it clears what is in it.
    func stop() {
        guard turn == .working, canStop, seams?.stop(tab) == true else { return }
        canStop = false
        isStopped = true
        stoppedAt = now()
    }

    /// "Looks right" and "Approve the change". Nothing unless `reading` allows it for this very text.
    func approve(digest: String) { answer(digest, true) }

    /// "Keep the old plan": puts the approved text back.
    func keepOldPlan(digest: String) {
        guard canKeepOldPlan else { return }
        answer(digest, false)
    }

    private func say(_ text: String) {
        // Looked at now and not as of the last beat: the person may have begun typing since.
        guard (seams?.draft(of: tab, fresh: true) ?? "").isEmpty else {
            turn = .typing
            promptWasEmpty = false
            return
        }
        // `somethingWasSent` runs inside, as for a message from anywhere else.
        if seams?.say(text, to: tab) == true { saying = text }
    }

    // MARK: Keys

    /// New keys ignore presses this long: the press was aimed at what was there before.
    private static let settling: TimeInterval = 0.5
    /// How long a message may go without its turn being seen before the person gets their keys back.
    private static let patience: TimeInterval = 5

    /// The keys the skill sent in this turn.
    private var sent: [GuideKey] = []
    private var keysCameUp = Date.distantPast
    private var settlingEnds: Task<Void, Never>?
    private var readingReply: Task<Void, Never>?

    /// What the tab's status said at the last look.
    private enum Seen { case nothing, busy, dialog, idle }
    private var seen = Seen.nothing
    /// When a message was last sent, until the agent is seen to start on it.
    private var sentAt: Date?
    private var promptWasEmpty = true
    private var stoppedAt = Date.distantPast

    /// Anything at all was sent to the agent: a key, the phone, another agent, Flight Deck itself.
    func somethingWasSent() {
        sentAt = now()
        sent = []
        if isStopped { isStopped = false }
        cargo.quiet()
        if trouble != nil { trouble = nil }
        put([])
        turn = .working
    }

    /// Published properties are written only when they change: the view redraws on every write.
    private func forgetMessage() {
        sentAt = nil
        if saying != nil { saying = nil }
    }

    /// What the agent changed. Checked by `StageRules` before it comes here.
    func receive(_ change: StageChange) {
        switch change {
        case .keys(let keys):
            sent = keys
            // The command and the status come by different ways, so the turn may be over already.
            if seen == .idle, sentAt == nil { offerKeys() }
        case .show(let url) where url.isFileURL: open(url)
        case .show(let url):
            document = nil
            product = url
            showings += 1
            building = nil
        case .building(let text): building = text
        }
    }

    /// Opens a file of the product here. False for one outside its folder, wherever a link in it leads.
    @discardableResult
    func open(_ file: URL) -> Bool {
        let file = file.resolvingSymlinksInPath().standardizedFileURL
        guard let root = cargo.root?.resolvingSymlinksInPath().standardizedFileURL, file.path.hasPrefix(root.path + "/") else { return false }
        document = Document(url: file, scope: root, showing: (document?.showing ?? 0) + 1)
        return true
    }

    func closeDocument() { if document != nil { document = nil } }

    private func put(_ new: [GuideKey]) {
        readingReply?.cancel()
        guard new != keys else { return }
        keys = new
        settlingEnds?.cancel()
        isSettling = !new.isEmpty
        guard isSettling else { return }
        keysCameUp = now()
        settlingEnds = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.settling))
            if !Task.isCancelled { self?.isSettling = false }
        }
    }

    /// The keys for the reply that has just ended: the skill's, or the standard set for such a reply.
    private func offerKeys() {
        // Keys the skill sent before it was cut off answer a question it never got to ask.
        if isStopped { return put(Self.afterStop) }
        guard sent.isEmpty else {
            put(sent)
            return readReply { _ in }
        }
        switch trouble {
        case .signedOut: return put([])
        case .failed: return put([Self.tryAgain])
        case nil: break
        }
        readReply { [weak self] reply in
            guard let self else { return }
            let asks = reply.map(StageRules.asks) ?? false
            // "What would you like to make?", which claude asks with no command before it, and whatever it
            // asks until there is a plan: "You decide" is no answer to any of those.
            let isOpening = asks && self.stamp?.hasBrief != true
            self.put(isOpening ? StageRules.openingKeys : StageRules.standardKeys(afterQuestion: asks))
        }
    }

    /// Also shows a product that the reply names and the agent did not show itself.
    private func readReply(_ then: @escaping (String?) -> Void) {
        readingReply?.cancel()
        readingReply = Task { [weak self, pause, seams, tab] in
            await pause()
            let reply = Task.isCancelled ? nil : await seams?.lastReply(of: tab)
            guard let self, !Task.isCancelled else { return }
            if product == nil, approval == .approved, let page = reply.flatMap(StageRules.localPage) { receive(.show(page)) }
            then(reply)
        }
    }

    /// Under "Yes" for a folder that is empty because Flight Deck has just made it.
    static let newFolderNote = "Flight Deck just made this empty folder for you."

    static let afterStop = [GuideKey(label: "Carry on", says: "Carry on from where you stopped."),
                            GuideKey(label: "Explain what you did", says: "Explain what you did so far.")]

    private static let tryAgain = GuideKey(label: "Try again", says: "Please try again.")

    /// Waits for what `refresh` started. For tests.
    func settle() async { await readingReply?.value }

    // MARK: Looking

    /// The app's beat, and every status commit.
    func refresh() {
        refreshPlan()
        refreshTurn()
        refreshCargo()
    }

    /// Tells the agent of new files once it can listen: between turns, and never over the person's words.
    private func refreshCargo() {
        guard let seams else { return }
        cargo.look(in: seams.filesRoot(of: tab))
        guard turn == .theirs, sentAt == nil, trouble == nil, let news = cargo.news else { return }
        say(news)
        if saying == news { cargo.wereTold() }
    }

    private func refreshTurn() {
        guard let seams else { return }
        let status = seams.status(of: tab), before = seen
        // The agent's own activity: with helpers running behind an idle prompt, the person can talk.
        switch status?.agentActivity {
        case nil: seen = .nothing
        case .busy?: seen = .busy
        case .waiting?: seen = status?.answerless == true || seams.gateHasDialog(tab) ? .busy : .dialog
        case .idle?: seen = .idle
        }
        if seen != .dialog { (dialog, choices, answered) = (nil, [], nil) }
        // Pressed and still going after a while: it did not take, so it can be pressed again.
        if seen == .busy, isStopped, now().timeIntervalSince(stoppedAt) > Self.patience { isStopped = false }
        let stoppable = seen == .busy && !isStopped
        if canStop != stoppable { canStop = stoppable }
        switch seen {
        case .nothing:
            put([])
            if building != nil { building = nil }
            let next: Turn = seams.showsSetupScreen(tab) ? .dialog : .working
            if turn != next { turn = next }
        case .busy:
            // Out of a dialog it is the same turn going on. And a message's own turn may have sent keys
            // already, before its status said it had begun: `somethingWasSent` dropped the older ones.
            if before == .idle, sentAt == nil { sent = [] }
            forgetMessage()
            put([])
            if trouble != nil { trouble = nil }
            if turn != .working { turn = .working }
        case .dialog: lookAtDialog(seams)
        case .idle:
            if building != nil, status?.activity == .idle { building = nil }
            // Read from the transcript, so it can come a moment after the turn has ended.
            let trouble = seams.trouble(of: tab), isNews = trouble != self.trouble
            if let at = sentAt {
                // Still to be typed, or typed and not seen to start. A turn too quick to be seen ends here too.
                guard !seams.hasQueuedPrompt(tab), now().timeIntervalSince(at) > Self.patience else { return }
                forgetMessage()
                if isNews { self.trouble = trouble }
                offerKeys()
            } else {
                if isNews { self.trouble = trouble }
                if before != .idle || isNews { offerKeys() }
            }
            let isEmpty = (seams.draft(of: tab, fresh: false) ?? "").isEmpty
            // An empty prompt may be one that was just sent, so it is believed on the second look.
            let next: Turn = isEmpty && (promptWasEmpty || turn != .typing) ? .theirs : .typing
            promptWasEmpty = isEmpty
            if turn != next { turn = next }
        }
    }

    // MARK: Dialogs

    private struct Choice {
        let key: GuideKey
        let answer: PromptAnswer
    }

    private var dialog: OpenPrompt?
    private var choices: [Choice] = []
    /// The dialog a key answered, and when.
    private var answered: (call: String, at: Date)?

    private func lookAtDialog(_ seams: GuideStageSeams) {
        forgetMessage()
        let call = seams.dialogCall(of: tab)
        if let call, call == answered?.call {
            // Accepted is not landed. One still up after a while is asked about in the terminal.
            if let answered, now().timeIntervalSince(answered.at) > Self.patience, turn != .dialog { turn = .dialog }
            return
        }
        // The words only when there is another dialog: reading them can mean reading the transcript.
        if call == nil || call != dialog?.callID {
            dialog = call.flatMap { call in seams.dialog(of: tab).flatMap { $0.callID == call ? $0 : nil } }
            choices = dialog.map(Self.choices) ?? []
            // "No, exit" stood first, in the colour of the expected answer. The row it presses stays its own.
            if let yes = choices.firstIndex(where: { $0.key.label == ScreenPromptReader.trustFolderLabel }), seams.asksToTrustNewFolder(tab) {
                let choice = choices.remove(at: yes)
                choices.insert(Choice(key: GuideKey(label: choice.key.label, says: choice.key.says, note: Self.newFolderNote), answer: choice.answer), at: 0)
            }
            // Keys that look the same for the next question are new keys all the same.
            put([])
            put(choices.map(\.key))
        }
        if turn != .dialog { turn = .dialog }
    }

    /// The choices of `open` as keys, or none when they cannot all be shown: some of them would hide the rest.
    private static func choices(of open: OpenPrompt) -> [Choice] {
        switch open {
        case .question(_, let questions):
            guard questions.count == 1, let question = questions.first, question.isAnswerable, !question.multiSelect,
                  (1...StageRules.maxKeys).contains(question.options.count) else { return [] }
            return question.options.enumerated().map { at, option in
                let label = VisibleText.spelledOut(option.label)
                return Choice(key: GuideKey(label: label, says: label, note: option.detail.map { VisibleText.spelledOut($0) }),
                              answer: .option(index: at, label: option.label))
            }
        case .permission:
            return [Choice(key: GuideKey(label: "Allow", says: "Allow", note: "Just this once"), answer: .allow),
                    Choice(key: GuideKey(label: "Don’t allow", says: "Don’t allow"), answer: .deny)]
        case .signIn: return []
        }
    }

    // MARK: The plan and its approval

    /// The two files an approval is made of, as they were last read.
    private struct Stamp: Equatable {
        private struct File: Equatable { var inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int }
        let root: URL?
        private let brief: File?, confirmation: File?
        let isAsked: Bool
        var hasBrief: Bool { brief != nil }

        init(root: URL?, isAsked: Bool) {
            func file(_ url: URL) -> File? {
                var info = stat()
                guard stat(url.path, &info) == 0 else { return nil }
                return File(inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
            }
            self.root = root
            self.isAsked = isAsked
            let project = root.map(GuideProject.init(root:))
            brief = project.flatMap { file($0.briefURL) }
            confirmation = project.flatMap { file($0.confirmationURL) }
        }
    }

    private static let changedNotice = "The plan changed while you were reading. Read it again before you approve it."

    private var stamp: Stamp?
    private var missedBrief = false
    private let request = UUID()

    /// Two `stat`s a beat, and a read only when one of them says so. Watching the folder instead misses a
    /// file written in place, and watching the file misses one that is replaced.
    private func refreshPlan(notice: String? = nil) {
        guard let seams else { return }
        let root = seams.projectRoot(of: tab), now = Stamp(root: root, isAsked: root.map(seams.isAsked) ?? false)
        guard now != stamp || notice != nil else { return }
        // An agent may save a file by deleting it and writing it again.
        if stamp?.hasBrief == true, !now.hasBrief, !missedBrief {
            missedBrief = true
            return
        }
        missedBrief = false
        stamp = now
        guard let root, now.hasBrief else { return show(.empty, .notReady) }
        let project = GuideProject(root: root)
        // One that cannot be shown whole cannot be approved here. What it said before stays up.
        guard let brief = try? BriefRequest.read(project) else {
            (changes, canKeepOldPlan) = ([], false)
            return offer(.notReady, nil)
        }
        let plan = Plan(markdown: brief.markdown)
        var old: BriefConfirmation?
        let next: Approval
        switch Brief.state(in: project) {
        case .confirmed(let confirmation) where confirmation.digest == brief.digest: next = .approved
        case .stale(let confirmation, brief.digest):
            next = .changed(digest: brief.digest)
            old = confirmation
        case .draft(brief.digest): next = plan.isComplete || now.isAsked ? .ready(digest: brief.digest) : .notReady
        default:
            // Written between the two reads.
            stamp = nil
            return
        }
        show(plan, next, old: old, reading: BriefRequest(id: request, project: root, markdown: brief.markdown, digest: brief.digest, notice: notice))
    }

    private func show(_ plan: Plan, _ approval: Approval, old: BriefConfirmation? = nil, reading: BriefRequest? = nil) {
        func visible(_ text: String) -> String {
            text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { VisibleText.spelledOut($0) }.joined(separator: "\n")
        }
        func visible(_ section: GuideKit.PlanSection) -> GuideKit.PlanSection {
            GuideKit.PlanSection(kind: section.kind, title: visible(section.title), text: visible(section.text), id: section.id)
        }
        let name = plan.name.map { visible($0) }, sections = plan.sections.map { visible($0) }
        if name != self.name {
            self.name = name
            if let name { seams?.planIsNamed(name, in: tab) }
        }
        if sections != self.plan { self.plan = sections }
        let changes = old?.approvedText.map {
            Plan.changes(from: Plan(markdown: $0), to: plan).map { Change(before: visible($0.before), after: visible($0.after)) }
        } ?? []
        if changes != self.changes { self.changes = changes }
        let canKeep = old?.approvedText != nil
        if canKeep != canKeepOldPlan { canKeepOldPlan = canKeep }
        offer(approval, reading)
    }

    private func offer(_ approval: Approval, _ request: BriefRequest?) {
        if approval != self.approval { self.approval = approval }
        switch approval {
        case .notReady, .approved: if reading != nil { reading = nil }
        case .ready, .changed:
            guard let request else { return }
            if let reading { return reading.show(request) }
            reading = BriefCardState(request: request, hold: hold) { [weak self] in self?.resolve($0, approved: $1) }
        }
    }

    /// Every answer goes through the card's own state, which refuses one given too soon or unread.
    private func answer(_ digest: String, _ approved: Bool) {
        guard let reading, reading.shown.digest == digest else { return }
        reading.answer(approved)
    }

    private func resolve(_ shown: BriefRequest, approved: Bool) {
        guard let seams else { return }
        var notice: String?
        do {
            if approved {
                try seams.approve(shown.project, digest: shown.digest, on: tab)
            } else {
                try seams.keepOldPlan(shown.project, over: shown.digest, on: tab)
            }
        } catch BriefError.changed {
            // They answered the old text, so the new one is shown.
            notice = Self.changedNotice
        } catch BriefError.noBrief, BriefError.noApprovedText {
        } catch {
            notice = "Couldn’t save your answer: \(error.localizedDescription)"
        }
        refreshPlan(notice: notice)
    }
}

/// What a stage asks of the app. `StoreGuideGateSeams` is the real one.
@MainActor
protocol GuideStageSeams: AnyObject {
    func status(of tab: UUID) -> SessionStatus?
    /// What is in the tab's prompt: "" for an empty one, nil when no prompt can be read. Wakes no sleeping tab.
    /// `fresh` for the screen as it is now and not as it was up to half a second ago.
    func draft(of tab: UUID, fresh: Bool) -> String?
    /// Whether the agent, not far enough along to report a status, shows a question of its own on the screen.
    func showsSetupScreen(_ tab: UUID) -> Bool
    /// Whether a message for this tab is accepted and not typed yet.
    func hasQueuedPrompt(_ tab: UUID) -> Bool
    /// Whether the last turn ended without an answer, as the tab's own error icon says it.
    func trouble(of tab: UUID) -> GuideStage.Trouble?
    /// The reply the last turn ended on; nil when it ended on anything else.
    func lastReply(of tab: UUID) async -> String?
    /// The id of the dialog that is up, from memory. Nil when it cannot be named.
    func dialogCall(of tab: UUID) -> String?
    /// That dialog in words. May read the disk.
    func dialog(of tab: UUID) -> OpenPrompt?
    /// Whether the dialog that is up asks about trusting a folder Flight Deck made in this run, with
    /// nothing in it. Reads the disk.
    func asksToTrustNewFolder(_ tab: UUID) -> Bool
    /// The plan has a name, or another one.
    func planIsNamed(_ name: String, in tab: UUID)
    /// Whether `GuideGate` has the dialog in hand, and the person is not needed.
    func gateHasDialog(_ tab: UUID) -> Bool
    func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in tab: UUID) -> Bool
    /// Stops the turn the tab's agent is on. False when there is none, or it could not be told.
    func stop(_ tab: UUID) -> Bool
    /// Types `text` into the tab and sends it, as the person. False when it was not taken.
    func say(_ text: String, to tab: UUID) -> Bool
    /// The folder holding the `.guide/` this tab works under. Reads the disk.
    func projectRoot(of tab: UUID) -> URL?
    /// The product's folder, for files: there before its plan is. Nil for the home folder, which is no product.
    func filesRoot(of tab: UUID) -> URL?
    /// Whether an agent waits for this project's brief to be confirmed.
    func isAsked(_ project: URL) -> Bool
    /// Throws what `Brief.confirm` and `Brief.keepConfirmed` throw.
    func approve(_ project: URL, digest: String, on tab: UUID) throws
    func keepOldPlan(_ project: URL, over digest: String, on tab: UUID) throws
}

/// Every open tab's stage, and whether the person wants to see them.
@MainActor
final class GuideStages: ObservableObject {
    /// Only guided tabs of a person who does not code have one.
    @Published private(set) var byTab: [UUID: GuideStage] = [:]
    /// The person's choice, for every tab, from the View menu or the panel's own button. Remembered.
    /// While it is false the brief card comes back, and `fd-guide keys` answers that no stage is open.
    @Published var isShown: Bool {
        didSet {
            guard isShown != oldValue else { return }
            defaults?.set(!isShown, forKey: Self.hiddenKey)
            onChange()
        }
    }

    /// How wide the person has made it, for every tab. Nil until they do. Remembered.
    @Published var width: CGFloat? {
        didSet { if width != oldValue { defaults?.set(width.map(Double.init), forKey: Self.widthKey) } }
    }
    private static let widthKey = "GuideStageWidth"

    /// Set once by `FleetService.init`, which owns the services a stage reads. No tab has one before that.
    var seams: GuideStageSeams?
    /// Called when a stage has come into the person's sight or gone out of it. A brief that waits on one
    /// that is gone needs its card back.
    var onChange: () -> Void = {}
    var defaults: UserDefaults?
    private static let hiddenKey = "GuideStageHidden"

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        isShown = defaults?.bool(forKey: Self.hiddenKey) != true
        width = (defaults?.object(forKey: Self.widthKey) as? Double).map { CGFloat($0) }
    }

    /// The stage to draw beside `tab`'s terminal, or nil.
    func visible(for tab: UUID?) -> GuideStage? { isShown ? tab.flatMap { byTab[$0] } : nil }

    /// The stage `tab` would have if the person had not hidden it: what its handle at the window's edge opens.
    func hidden(for tab: UUID?) -> GuideStage? { isShown ? nil : tab.flatMap { byTab[$0] } }

    /// Gives each of `tabs` a stage, and takes away every other.
    func sync(_ tabs: Set<UUID>) {
        let gone = Set(byTab.keys).subtracting(tabs), new = tabs.subtracting(byTab.keys)
        guard let seams, !gone.isEmpty || !new.isEmpty else { return }
        for tab in gone { byTab[tab] = nil }
        for tab in new {
            let stage = GuideStage(tab: tab, seams: seams)
            byTab[tab] = stage
            stage.refresh()
        }
        onChange()
    }

    func close(_ tab: UUID) { if byTab[tab] != nil { byTab[tab] = nil } }

    /// Costs a coder one look at an empty dictionary.
    func refresh() { for stage in byTab.values { stage.refresh() } }

    func somethingWasSent(to tab: UUID) { byTab[tab]?.somethingWasSent() }

    /// False when `tab` has no stage open.
    func apply(_ change: StageChange, to tab: UUID) -> Bool {
        guard let stage = visible(for: tab) else { return false }
        if case .show(let url) = change, url.isFileURL { return stage.open(url) }
        stage.receive(change)
        return true
    }
}

/// The stage at each step of a conversation, for previews and layout tests. Nothing is behind it: its
/// keys type nowhere.
@MainActor
enum PreviewStage {
    enum Step: CaseIterable {
        case opening, question, typing, working, dialog, unreadableDialog, ready, approved, building, product, changed
    }

    private static let filled: [GuideKit.PlanSection] = [
        GuideKit.PlanSection(kind: .what, text: "A page where people order bread for Saturday."),
        GuideKit.PlanSection(kind: .who, text: "Regulars who already know the bakery."),
        GuideKit.PlanSection(kind: .first, text: "- Loaves and prices\n- An order form\n- A Friday baking list"),
        GuideKit.PlanSection(kind: .later, text: "Paying online. Delivery."),
        GuideKit.PlanSection(kind: .cost, text: "Free to build. Up to $20 a month once it’s online."),
    ]
    private static let answers = [
        GuideKey(label: "My regulars", says: "My regulars. They already know us.", note: "They know the bakery"),
        GuideKey(label: "Anyone nearby", says: "Anyone nearby. I want new customers too.", note: "New customers too"),
        GuideKey(label: "You decide", says: "You decide. Pick what’s simplest."),
    ]

    static func make(_ step: Step) -> GuideStage { GuideStage.fixture(step, filled: filled, answers: answers) }
}

extension GuideStage {
    fileprivate static func fixture(_ step: PreviewStage.Step, filled: [GuideKit.PlanSection], answers: [GuideKey]) -> GuideStage {
        let stage = GuideStage(tab: UUID())
        let digest = "preview"
        func show(_ sections: Int) {
            stage.name = sections > 0 ? "Saturday Bread" : nil
            stage.plan = filled.enumerated().map { $0 < sections ? $1 : GuideKit.PlanSection(kind: $1.kind) }
        }
        func read() {
            let text = filled.map { "## \($0.title)\n\($0.text)" }.joined(separator: "\n\n")
            stage.reading = BriefCardState(
                request: BriefRequest(id: UUID(), project: URL(fileURLWithPath: "/Products/Saturday Bread"), markdown: text, digest: digest),
                hold: .seconds(1), onAnswer: { _, _ in })
        }
        stage.turn = .theirs
        show(5)
        switch step {
        case .opening:
            show(0)
            stage.keys = StageRules.openingKeys
        case .question:
            show(1)
            stage.keys = answers
        case .typing:
            show(1)
            stage.keys = answers
            stage.turn = .typing
        case .working:
            show(1)
            stage.turn = .working
            stage.canStop = true
        case .dialog:
            stage.turn = .dialog
            stage.keys = [GuideKey(label: "Yes", says: "Yes"), GuideKey(label: "No", says: "No")]
        case .unreadableDialog: stage.turn = .dialog
        case .ready:
            stage.approval = .ready(digest: digest)
            read()
        case .approved: stage.approval = .approved
        case .building:
            stage.approval = .approved
            stage.turn = .working
            stage.building = "Adding your prices"
            stage.canStop = true
        case .product:
            stage.approval = .approved
            stage.product = URL(string: "http://localhost:3000")
            stage.keys = [GuideKey(label: "What’s next?", says: "What’s next?"),
                          GuideKey(label: "Explain what you did", says: "Explain what you did.")]
        case .changed:
            let now = GuideKit.PlanSection(kind: .later, text: "Delivery.")
            stage.plan[3] = now
            stage.changes = [Change(before: filled[3], after: now)]
            stage.canKeepOldPlan = true
            stage.approval = .changed(digest: digest)
            read()
        }
        return stage
    }
}
