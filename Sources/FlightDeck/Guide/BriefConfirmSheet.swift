import Foundation
import GuideKit
import OSLog
import SwiftUI

// The card that confirms the direction brief. Claude's plan approval does it for claude; no other
// agent has one, so `fd-guide brief request-confirm` asks for this card (`guide.confirmBrief`). The
// card's own view is `BriefConfirmCard`.

/// What the card shows.
struct BriefRequest: Identifiable, Equatable {
    let id: UUID
    let project: URL
    let markdown: String
    /// Of the bytes `markdown` was read from. Confirming names it, so only this text is confirmed.
    let digest: String
    /// Why the card is still up after "Confirm".
    var notice: String?

    /// More than a person reads on a card is more than they would be agreeing to.
    static let maxBytes = 32 * 1024

    /// The brief as a card can show it. Throws `BriefError.noBrief` or `BriefUnshowable`.
    static func read(_ project: GuideProject) throws -> (markdown: String, digest: String) {
        guard let data = try? Data(contentsOf: project.briefURL) else { throw BriefError.noBrief }
        guard data.count <= maxBytes else { throw BriefUnshowable.tooLong }
        guard let markdown = String(data: data, encoding: .utf8) else { throw BriefUnshowable.notText }
        return (markdown, Brief.digest(of: data))
    }
}

/// A brief the person could not be shown whole, with the sentence that tells the agent what to do.
enum BriefUnshowable: Error, CaseIterable {
    case tooLong, notText

    var code: String {
        switch self {
        case .tooLong: "brief_too_long"
        case .notText: "brief_not_text"
        }
    }

    var message: String {
        switch self {
        case .tooLong: "The direction brief is longer than 32 KB. Shorten it, then ask again."
        case .notText: "The direction brief is not UTF-8 text. Write it again, then ask again."
        }
    }
}

// MARK: - Queue

/// The briefs waiting for the person, one card at a time.
///
/// A brief that is on the stage of a tab that asked gets no card: the stage's button answers it
/// (`GuideStage`). It waits here all the same, so the command, the tab and the notice hear of it alike.
///
/// A card outlives the command that asked for it. An agent's shell tool ends a command after a time
/// the agent chose, and the person may read for longer than that.
@MainActor
final class BriefConfirmQueue: ObservableObject {
    private struct Ask {
        let id = UUID()
        /// The tab whose agent asked. Nil when that is not known, as for a plain shell.
        let tab: UUID?
        /// The tabs that may have asked. Empty for a shell outside every tab.
        let askers: Set<UUID>
        /// The command still waiting; nil once it stopped, or when it never waited.
        var waiter: CheckedContinuation<Bool, Error>?
    }

    private struct Entry {
        let id = UUID()
        let project: GuideProject
        var asks: [Ask]
        /// How often in a row `check` found nothing it could show.
        var misses = 0
    }

    /// The card that is up: the first entry's that is on no stage.
    @Published private(set) var pending: BriefRequest?
    private var entries: [Entry] = []
    private let isIdle: (_ tab: UUID) -> Bool
    private let tell: (_ message: String, _ tab: UUID) -> Void
    /// Whether a tab that asked shows this project's brief on a stage the person can see.
    var isOnStage: (_ project: URL, _ askers: Set<UUID>) -> Bool = { _, _ in false }
    private var watch: Task<Void, Never>?
    /// Called when a change to `waiting` has settled, by whatever changed it: a request, an answer, a
    /// withdrawal, or `check`. Not in between, when one card has gone and the next is not up yet.
    var onChange: () -> Void = {}
    /// Every brief still to be answered: its card, and for each request the tab that asked, or those that may have.
    var waiting: [(card: UUID, askers: [Set<UUID>])] {
        entries.map { ($0.id, $0.asks.map { ask in ask.tab.map { [$0] } ?? ask.askers }) }
    }

    /// `tell` sends the answer to a tab that asked, when no command of its own will bring it: none is
    /// waiting, or the tab `isIdle` and its turn ended without it.
    init(isIdle: @escaping (_ tab: UUID) -> Bool = { _ in false },
         tell: @escaping (_ message: String, _ tab: UUID) -> Void = { _, _ in }) {
        self.isIdle = isIdle
        self.tell = tell
    }

    /// Asks, and waits: true once the person confirmed the brief, false for "Keep editing". Joins the
    /// card that is already up for this brief. Throws `BriefError.noBrief` when there is nothing to
    /// show and `CancellationError` when the request was withdrawn. Cancelling the task only stops the
    /// waiting.
    func request(project: URL, tab: UUID? = nil, askers: Set<UUID> = []) async throws -> Bool {
        var ask = Ask(tab: tab, askers: askers)
        let id = ask.id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                ask.waiter = waiter
                add(ask, for: project)
                if Task.isCancelled { stopWaiting(id) }
            }
        } onCancel: {
            Task { @MainActor in self.stopWaiting(id) }
        }
    }

    /// Asks without waiting.
    func post(project: URL, tab: UUID?, askers: Set<UUID>) { add(Ask(tab: tab, askers: askers), for: project) }

    private func add(_ ask: Ask, for root: URL) {
        defer { onChange() }
        let project = GuideProject(root: root)
        let open = entries.firstIndex { $0.project.root == root }
        // These very bytes are agreed to already, so whoever waits for them has the answer too. The one
        // who has just asked hears it from the command, whatever its tab is thought to be doing.
        if Brief.state(in: project).isConfirmed {
            if let open { finish(entries[open].id, .success(true)) }
            if let waiter = ask.waiter { waiter.resume(returning: true) } else if let tab = ask.tab { tell(BriefAnswer.confirmed, tab) }
            return
        }
        if let open { entries[open].asks.append(ask) } else { entries.append(Entry(project: project, asks: [ask])) }
        // Asked again after an edit: the old text is not worth an answer.
        if let open, let shown = pending, shown.id == entries[open].id, let brief = try? BriefRequest.read(project), brief.digest != shown.digest {
            show(entries[open], notice: Self.changed)
        }
        showNext()
    }

    private static let changed = "The brief changed while this card was open. Read it again before you confirm."

    /// Looks at the waiting briefs again, since a card may stay up for hours. One confirmed elsewhere is
    /// answered, and one that cannot be shown any more is withdrawn: its card asks about nothing. Two
    /// misses in a row, because an agent may save a file by deleting it and writing it again.
    func check() {
        defer { onChange() }
        for entry in entries {
            if Brief.state(in: entry.project).isConfirmed {
                finish(entry.id, .success(true))
                continue
            }
            do {
                _ = try BriefRequest.read(entry.project)
                setMisses(0, entry.id)
            } catch {
                if entry.misses > 0 { finish(entry.id, .failure(error)) } else { setMisses(1, entry.id) }
            }
        }
    }

    private func setMisses(_ misses: Int, _ id: UUID) {
        if let at = entries.firstIndex(where: { $0.id == id }) { entries[at].misses = misses }
    }

    /// Looks once a second, and only while a card is up.
    private func keepWatch() {
        guard !entries.isEmpty else {
            watch?.cancel()
            watch = nil
            return
        }
        guard watch == nil else { return }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.check()
            }
        }
    }

    private func stopWaiting(_ id: UUID) {
        for (at, entry) in entries.enumerated() {
            guard let ask = entry.asks.firstIndex(where: { $0.id == id }) else { continue }
            let waiter = entry.asks[ask].waiter
            entries[at].asks[ask].waiter = nil
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// The person's answer to `shown`, the card they were looking at. Nothing when another card has
    /// taken its place: the second click of a double click, or a sheet still closing, would otherwise
    /// answer one they never read.
    func resolve(_ shown: BriefRequest, confirmed: Bool) {
        guard pending?.id == shown.id, let entry = entries.first(where: { $0.id == shown.id }) else { return }
        defer { onChange() }
        guard confirmed else { return finish(entry.id, .success(false)) }
        do {
            try Brief.confirm(in: entry.project, via: "card", now: Date(), expecting: shown.digest)
            finish(entry.id, .success(true))
        } catch BriefError.changed {
            // Edited while the person read. They agreed to the old text, so show them the new one.
            show(entry, notice: Self.changed)
        } catch BriefError.noBrief {
            finish(entry.id, .failure(BriefError.noBrief))
        } catch {
            pending?.notice = "Couldn’t save the confirmation: \(error.localizedDescription)"
        }
    }

    // MARK: On a stage

    /// Whether anybody waits for this project's brief.
    func isAsked(_ project: URL) -> Bool { entry(for: project) != nil }

    /// The person closed the stage, or opened it: its brief gets a card now, or needs none any more.
    func stagesChanged() {
        defer { onChange() }
        if let shown = pending, let entry = entries.first(where: { $0.id == shown.id }), hasStage(entry) { pending = nil }
        showNext()
    }

    /// "Looks right" on `tab`'s stage. Throws what `Brief.confirm` throws, and then nobody is told anything.
    func approve(_ project: URL, digest: String, on tab: UUID) throws {
        try Brief.confirm(in: GuideProject(root: project), via: "stage", now: Date(), expecting: digest)
        settle(project, .success(true), saying: nil, on: tab)
    }

    /// "Keep the old plan" on `tab`'s stage. A command that waits hears that the change was not approved,
    /// and its exit code cannot say more, so the tab is told the rest whoever waits.
    func keepOldPlan(_ project: URL, over digest: String, on tab: UUID) throws {
        try Brief.keepConfirmed(in: GuideProject(root: project), over: digest)
        settle(project, .success(false), saying: BriefAnswer.keptOld, on: tab)
    }

    /// Answers whoever asked, or tells `tab` when nobody did: the plan can be answered as soon as it is whole.
    private func settle(_ project: URL, _ result: Result<Bool, Error>, saying message: String?, on tab: UUID) {
        defer { onChange() }
        let entry = entry(for: project)
        if let entry { finish(entry.id, result, saying: message) }
        if entry?.asks.contains(where: { $0.tab != nil || $0.waiter != nil }) != true { tell(message ?? BriefAnswer.message(for: result), tab) }
    }

    private func entry(for project: URL) -> Entry? {
        // Links resolved on both sides: the one that asked named the folder its own way.
        let path = project.resolvingSymlinksInPath().path
        return entries.first { $0.project.root.resolvingSymlinksInPath().path == path }
    }

    private func hasStage(_ entry: Entry) -> Bool {
        isOnStage(entry.project.root, entry.asks.reduce(into: []) { $0.formUnion($1.tab.map { [$0] } ?? $1.askers) })
    }

    // MARK: Ending

    /// Takes back every request whose project root and askers match, and the card of a brief nobody
    /// asks about any more.
    func withdraw(where isOrphaned: (URL, Set<UUID>) -> Bool) {
        defer { onChange() }
        for at in entries.indices.reversed() {
            let root = entries[at].project.root
            let orphans = entries[at].asks.filter { isOrphaned(root, $0.askers) }
            entries[at].asks.removeAll { ask in orphans.contains { $0.id == ask.id } }
            if entries[at].asks.isEmpty {
                let entry = entries.remove(at: at)
                if pending?.id == entry.id { pending = nil }
            }
            orphans.forEach { $0.waiter?.resume(throwing: CancellationError()) }
        }
        showNext()
    }

    /// `message` is what the tabs are told in place of `result`'s own, and then each is told, for a command
    /// that waits brings only yes or no.
    private func finish(_ id: UUID, _ result: Result<Bool, Error>, saying message: String? = nil) {
        guard let at = entries.firstIndex(where: { $0.id == id }) else { return }
        let asks = entries.remove(at: at).asks
        if pending?.id == id { pending = nil }
        asks.forEach { $0.waiter?.resume(with: result) }
        // Once for each tab. A tab in the middle of its turn hears from its command and not twice. One
        // whose turn is over has stopped reading that command, connected or not: codex hands a slow
        // command back to the agent and keeps it running.
        let heard = Set(asks.filter { $0.waiter != nil }.compactMap(\.tab))
        for tab in Set(asks.compactMap(\.tab)) where message != nil || isIdle(tab) || !heard.contains(tab) {
            tell(message ?? BriefAnswer.message(for: result), tab)
        }
        showNext()
    }

    private func showNext() {
        keepWatch()
        guard pending == nil, let entry = entries.first(where: { !hasStage($0) }) else { return }
        // Approved another way while it waited its turn.
        if Brief.state(in: entry.project).isConfirmed { return finish(entry.id, .success(true)) }
        show(entry, notice: nil)
    }

    private func show(_ entry: Entry, notice: String?) {
        do {
            let brief = try BriefRequest.read(entry.project)
            pending = BriefRequest(id: entry.id, project: entry.project.root, markdown: brief.markdown,
                                   digest: brief.digest, notice: notice)
        } catch { finish(entry.id, .failure(error)) }
    }
}

/// What the agent is told when no command of its own brings it the answer.
enum BriefAnswer {
    static let confirmed = GuideGate.followUpPrefix + "the person confirmed the direction. Continue with the work. When the product answers on this Mac, run `fd-guide show` with its address: the person sees it only there."
    static let keepEditing = GuideGate.followUpPrefix + "the person wants to change the direction. Ask them what to change."

    /// After "Keep the old plan" on the stage. The brief is confirmed again by then, as it was.
    static let keptOld = GuideGate.followUpPrefix + "the person kept the old plan, and Flight Deck has put its text back in "
        + ".guide/direction.md. Do not build the change. Read the plan again and go on with it."

    static let gone = GuideGate.followUpPrefix + "the direction brief is gone, so the person could not confirm it. Write it again, then ask again."

    static func message(for result: Result<Bool, Error>) -> String {
        switch result {
        case .success(let isConfirmed): isConfirmed ? confirmed : keepEditing
        case .failure(let unshowable as BriefUnshowable): message(for: unshowable)
        case .failure: gone
        }
    }

    static func isTold(_ text: String) -> Bool {
        ([confirmed, keepEditing, keptOld, gone] + BriefUnshowable.allCases.map(message(for:)))
            .contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func message(for unshowable: BriefUnshowable) -> String { GuideGate.followUpPrefix + unshowable.message }
}

// MARK: - Which project

/// A brief that may be put in front of the person, and the tabs that may have asked for it.
struct BriefProject: Equatable {
    let root: URL
    let askers: Set<UUID>
}

enum BriefProjectRefusal: Error, Equatable {
    case notOpen(URL), notGuided(URL), outOfScope

    var code: String {
        switch self {
        case .notOpen: "unknown_project"
        case .notGuided: "not_guided"
        case .outOfScope: "out_of_scope"
        }
    }

    var message: String? {
        switch self {
        case .notOpen(let root): "\(root.path) is not a project open in Flight Deck."
        case .notGuided(let root): "\(root.path) is not a guided project."
        case .outOfScope: nil
        }
    }
}

private let briefLogger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "guide")

extension SessionStore {
    /// The guided project `path` is in, for a request from tab `caller` (nil when no tab is known).
    /// `ownProjectOnly` refuses any project but the caller's own.
    func briefProject(at path: String, caller: UUID? = nil, ownProjectOnly: Bool = false) -> Result<BriefProject, BriefProjectRefusal> {
        let root = briefRoot(of: path)
        let owners = briefOwners(of: root)
        guard !owners.isEmpty else { return .failure(.notOpen(root)) }
        let guided = owners.filter { preferences?.isGuided(project: $0.url.path) ?? false }
        guard !guided.isEmpty else { return .failure(.notGuided(root)) }
        if ownProjectOnly, !guided.contains(where: { $0.id == caller.flatMap(projectID(ofSession:)) }) {
            return .failure(.outOfScope)
        }
        // An OpenCode server's commands do not say which tab they are for: any tab on this brief may have asked.
        let askers = caller.map { [$0] } ?? guided.flatMap(\.sessions).filter { Self.guideRoots(of: $0).contains(root) }.map(\.id)
        return .success(BriefProject(root: root, askers: Set(askers)))
    }

    /// Takes back what nobody needs answered: every tab that may have asked is closed, or the project
    /// is no longer guided. A brief that is no open tab's any more is kept for its tab, which may only
    /// have left the worktree it asked from.
    func withdrawOrphanedBriefs() {
        briefConfirms.withdraw { root, askers in
            let owners = briefOwners(of: root)
            if !owners.isEmpty, !owners.contains(where: { preferences?.isGuided(project: $0.url.path) ?? false }) { return true }
            return askers.isEmpty ? owners.isEmpty : !askers.contains(where: sessionExists)
        }
    }

    /// The answer to a card whose command is not there to bring it. A message like any other, so it
    /// queues behind a running turn.
    func tellBriefAnswer(_ message: String, to tab: UUID) {
        let sent = submitPrompt(message, token: UUID(), to: tab)
        if let code = sent.errorCode { briefLogger.error("the brief's answer did not reach its tab: \(code, privacy: .public)") }
    }

    /// The open projects whose brief lives at `root`: the project's own folder, or where one of its
    /// tabs works, since a worktree with its own brief is gated by that one (`StoreGuideGateSeams.projectRoot`).
    private func briefOwners(of root: URL) -> [Repo] {
        repos.filter { repo in
            Self.resolved(repo.url.path) == root || repo.sessions.contains { Self.guideRoots(of: $0).contains(root) }
        }
    }

    private static func guideRoots(of session: Session) -> [URL] {
        let project = resolved(session.workingDirectory)
        return [guideRoot(of: resolved(session.transcriptDirectory), project: project), project]
    }

    /// Where the brief of `path` lives. The open project `path` is in, the innermost one, ends the search:
    /// a card for a project with no brief yet would otherwise show, and confirm, one from a folder above.
    private func briefRoot(of path: String) -> URL {
        let folder = Self.resolved(path)
        let project = repos.map { Self.resolved($0.url.path) }
            .filter { folder == $0 || folder.path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
        return Self.guideRoot(of: folder, project: project)
    }

    /// The folder holding `.guide/` at or above `folder` and no higher than `project`; with none, the
    /// project's own folder, or `folder` when it is in no project.
    private static func guideRoot(of folder: URL, project: URL?) -> URL {
        resolved((GuideProject.locate(from: folder, ceiling: project)?.root ?? project ?? folder).path)
    }

    /// Symlinks are resolved because a command reports its folder resolved, and a project may be open
    /// through a link.
    private static func resolved(_ path: String) -> URL {
        URL(fileURLWithPath: URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path, isDirectory: true)
    }
}

// MARK: - Text

enum BriefText {
    /// The brief's own source, with its headings and list markers styled and nothing taken out.
    /// Rendered as markdown it has places to put text that is never drawn (a link's title, a
    /// reference's definition), and the person would confirm that text unseen.
    static func rendered(_ markdown: String) -> NSAttributedString {
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.preferredFont(forTextStyle: .callout), .foregroundColor: NSColor.labelColor]
        let heading = body.merging([.font: NSFont.preferredFont(forTextStyle: .headline)]) { $1 }
        let listMark = body.merging([.foregroundColor: NSColor.secondaryLabelColor]) { $1 }
        let text = NSMutableAttributedString()
        func append(_ string: String, _ attributes: [NSAttributedString.Key: Any]) {
            if !string.isEmpty { text.append(NSAttributedString(string: string, attributes: attributes)) }
        }
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (at, line) in lines.enumerated() {
            if at > 0 { append("\n", body) }
            if isHeading(line) {
                append(visible(line), heading)
                continue
            }
            let indent = line.prefix(while: \.isWhitespace)
            let marker = listMarker(line.dropFirst(indent.count))
            append(visible(indent), body)
            append(marker, listMark)
            append(visible(line.dropFirst(indent.count + marker.count)), body)
        }
        return text
    }

    private static func isHeading(_ line: Substring) -> Bool {
        let marks = line.prefix { $0 == "#" }.count
        return (1...6).contains(marks) && line.dropFirst(marks).first == " "
    }

    /// `-`, `*`, `+`, `1.` or `1)`, with a space after it. Empty when the line is no list item.
    static func listMarker(_ line: Substring) -> String {
        let number = line.prefix { $0.isASCII && $0.isNumber }
        let marker = line.prefix(number.count + 1)
        guard let last = marker.last, (number.isEmpty ? "-*+" : ".)").contains(last),
              line.dropFirst(marker.count).first == " " else { return "" }
        return String(marker)
    }

    static func visible(_ line: Substring) -> String { VisibleText.spelledOut(line) }
}

// MARK: - Sheet

/// Presents the queue's card over the window. Its own modifier so that `RootView`, which does not
/// observe the queue, is not redrawn by it.
struct BriefConfirmPresenter: ViewModifier {
    let sheets: RootSheets
    @ObservedObject var queue: BriefConfirmQueue
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        // Nothing to set: only an answer ends a card, and the system's own dismissal, as one card
        // makes way for the next, would otherwise answer the next one for the person.
        content.sheet(.brief, in: sheets, item: Binding(get: { queue.pending }, set: { _ in }), onDismiss: onDismiss) { request in
            BriefConfirmSheet(queue: queue, shown: request)
        }
    }
}

/// Follows the queue, so a brief that changed is redrawn on the card that is already up.
///
/// Its own state for each card: a sheet that reused the last one's would come up read and answerable.
struct BriefConfirmSheet: View {
    @ObservedObject var queue: BriefConfirmQueue
    let shown: BriefRequest

    var body: some View {
        BriefConfirmCard(request: queue.pending.flatMap { $0.id == shown.id ? $0 : nil } ?? shown,
                         onAnswer: queue.resolve(_:confirmed:))
            .id(shown.id)
    }
}
