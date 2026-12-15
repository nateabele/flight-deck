import Foundation
import GuideKit
import OSLog
import SwiftUI

// The card that confirms the direction brief. Claude's plan approval does it for claude; no other
// agent has one, so `fd-guide brief request-confirm` asks for this card (`guide.confirmBrief`).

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
enum BriefUnshowable: Error {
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
    }

    /// The card that is up: always the first entry's.
    @Published private(set) var pending: BriefRequest?
    private var entries: [Entry] = []
    private let tell: (_ confirmed: Bool, _ tab: UUID) -> Void
    /// Called when a change to `waiting` has settled. A brief that is agreed to already is added and
    /// finished in one step, and the person must not hear of it in between.
    var onChange: () -> Void = {}
    /// Every brief still to be answered: its card, and for each request the tab that asked, or those that may have.
    var waiting: [(card: UUID, askers: [Set<UUID>])] {
        entries.map { ($0.id, $0.asks.map { ask in ask.tab.map { [$0] } ?? ask.askers }) }
    }

    /// `tell` gives the answer to a tab that asked and has no command left waiting for it.
    init(tell: @escaping (_ confirmed: Bool, _ tab: UUID) -> Void = { _, _ in }) { self.tell = tell }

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
        let entry: UUID
        if let open = entries.firstIndex(where: { $0.project.root == root }) {
            entries[open].asks.append(ask)
            entry = entries[open].id
        } else {
            entries.append(Entry(project: GuideProject(root: root), asks: [ask]))
            entry = entries[entries.count - 1].id
        }
        // These very bytes are agreed to already, whoever's card is up.
        if Brief.state(in: GuideProject(root: root)).isConfirmed { return finish(entry, .success(true)) }
        showNext()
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
        guard pending?.id == shown.id, let entry = entries.first else { return }
        defer { onChange() }
        guard confirmed else { return finish(entry.id, .success(false)) }
        do {
            try Brief.confirm(in: entry.project, via: "card", now: Date(), expecting: shown.digest)
            finish(entry.id, .success(true))
        } catch BriefError.changed {
            // Edited while the person read. They agreed to the old text, so show them the new one.
            show(entry, notice: "The brief changed while this card was open. Read it again before you confirm.")
        } catch BriefError.noBrief {
            finish(entry.id, .failure(BriefError.noBrief))
        } catch {
            pending?.notice = "Couldn’t save the confirmation: \(error.localizedDescription)"
        }
    }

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

    private func finish(_ id: UUID, _ result: Result<Bool, Error>) {
        guard let at = entries.firstIndex(where: { $0.id == id }) else { return }
        let asks = entries.remove(at: at).asks
        if pending?.id == id { pending = nil }
        asks.forEach { $0.waiter?.resume(with: result) }
        if case .success(let confirmed) = result {
            // Once for each tab, and not when a command of its own has the answer.
            let heard = Set(asks.filter { $0.waiter != nil }.compactMap(\.tab))
            Set(asks.compactMap(\.tab)).subtracting(heard).forEach { tell(confirmed, $0) }
        }
        showNext()
    }

    private func showNext() {
        guard pending == nil, let entry = entries.first else { return }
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

/// What the agent is told when no command of its own waits for the answer.
enum BriefAnswer {
    static let confirmed = GuideGate.followUpPrefix + "the person confirmed the direction. Continue with the work."
    static let keepEditing = GuideGate.followUpPrefix + "the person wants to change the direction. Ask them what to change."

    static func isTold(_ text: String) -> Bool {
        [confirmed, keepEditing].contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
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

    /// The person answered a card after the command that asked for it stopped waiting. A message like
    /// any other, so it queues behind a running turn.
    func tellBriefAnswer(_ confirmed: Bool, to tab: UUID) {
        let sent = submitPrompt(confirmed ? BriefAnswer.confirmed : BriefAnswer.keepEditing, token: UUID(), to: tab)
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
    static func rendered(_ markdown: String) -> AttributedString {
        var text = AttributedString()
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (at, line) in lines.enumerated() {
            if at > 0 { text.append(AttributedString("\n")) }
            if isHeading(line) {
                var heading = AttributedString(visible(line))
                heading.font = .headline
                text.append(heading)
                continue
            }
            let indent = line.prefix(while: \.isWhitespace)
            var marker = AttributedString(listMarker(line.dropFirst(indent.count)))
            let rest = line.dropFirst(indent.count + marker.characters.count)
            marker.foregroundColor = .secondary
            text.append(AttributedString(visible(indent)))
            text.append(marker)
            text.append(AttributedString(visible(rest)))
        }
        return text
    }

    private static func isHeading(_ line: Substring) -> Bool {
        let marks = line.prefix { $0 == "#" }.count
        return (1...6).contains(marks) && line.dropFirst(marks).first == " "
    }

    /// `-`, `*`, `+`, `1.` or `1)`, with a space after it. Empty when the line is no list item.
    private static func listMarker(_ line: Substring) -> String {
        let number = line.prefix { $0.isASCII && $0.isNumber }
        let marker = line.prefix(number.count + 1)
        guard let last = marker.last, (number.isEmpty ? "-*+" : ".)").contains(last),
              line.dropFirst(marker.count).first == " " else { return "" }
        return String(marker)
    }

    /// `line` with each character that draws nothing, or that reorders its neighbours, spelled out.
    private static func visible(_ line: Substring) -> String {
        var out = String.UnicodeScalarView()
        for scalar in line.unicodeScalars {
            if isInvisible(scalar) { out.append(contentsOf: "‹U+\(String(format: "%04X", scalar.value))›".unicodeScalars) }
            else { out.append(scalar) }
        }
        return String(out)
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        // A tab is a space, and the two variation selectors only pick how the emoji before them is drawn.
        case "\t", "\u{FE0E}", "\u{FE0F}": return false
        case "\u{2800}": return true   // a braille cell with no dots
        default: break
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .unassigned: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}

// MARK: - Card

/// The card as a pure function of its request.
struct BriefConfirmCard: View {
    let request: BriefRequest
    let onAnswer: (Bool) -> Void

    /// The text the buttons are ready for. It trails the text shown by a moment, so a click meant for
    /// whatever was there before answers nothing.
    @State private var readable: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Confirm the direction").font(.headline)
                Text(request.project.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let notice = request.notice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("brief-confirm-notice")
            }
            ScrollView {
                Text(BriefText.rendered(request.markdown))
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 420)
            HStack {
                Spacer()
                // No shortcuts: the card comes up on its own, and a Return or an Escape meant for the
                // terminal behind it would answer a brief nobody read.
                Button("Keep editing") { onAnswer(false) }
                    .accessibilityIdentifier("brief-confirm-keep-editing")
                Button("Confirm") { onAnswer(true) }
                    .accessibilityIdentifier("brief-confirm-confirm")
            }
            .disabled(readable != request.digest)
        }
        .padding(16)
        .frame(width: 520, alignment: .leading)
        .interactiveDismissDisabled()
        .background(QuitsUnderSheet())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("brief-confirm-sheet")
        .task(id: request.digest) {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { readable = request.digest }
        }
    }
}

/// Lets ⌘Q work while the card is up. AppKit refuses to quit under a sheet, and this one comes up by
/// itself and may stay for hours; quitting only withdraws the request.
private struct QuitsUnderSheet: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.preventsApplicationTerminationWhenModal = false
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}

/// Presents the queue's card over the window. Its own modifier so that `RootView`, which does not
/// observe the queue, is not redrawn by it.
struct BriefConfirmPresenter: ViewModifier {
    @ObservedObject var queue: BriefConfirmQueue
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        // Nothing to set: only an answer ends a card, and the system's own dismissal, as one card
        // makes way for the next, would otherwise answer the next one for the person.
        content.sheet(item: Binding(get: { queue.pending }, set: { _ in }), onDismiss: onDismiss) { request in
            BriefConfirmSheet(queue: queue, shown: request)
        }
    }
}

/// Follows the queue, so a brief that changed is redrawn on the card that is already up.
private struct BriefConfirmSheet: View {
    @ObservedObject var queue: BriefConfirmQueue
    let shown: BriefRequest

    var body: some View {
        BriefConfirmCard(request: queue.pending.flatMap { $0.id == shown.id ? $0 : nil } ?? shown,
                         onAnswer: { queue.resolve(shown, confirmed: $0) })
    }
}
