import Foundation
import GuideKit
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
}

// MARK: - Queue

/// The briefs waiting for the person, one card at a time.
@MainActor
final class BriefConfirmQueue: ObservableObject {
    private struct Entry {
        let id: UUID
        let project: GuideProject
        /// The tabs that may have asked. Empty when none is known, as for a shell outside every tab.
        let askers: Set<UUID>
        let answer: CheckedContinuation<Bool, Error>
    }

    /// The card that is up: always the first entry's.
    @Published private(set) var pending: BriefRequest?
    private var entries: [Entry] = []

    /// True once the person confirmed the brief, false for "Keep editing". Throws `BriefError.noBrief`
    /// when there is nothing to show and `CancellationError` when the request was withdrawn, which
    /// cancelling the task does.
    func request(project: URL, askers: Set<UUID> = []) async throws -> Bool {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer in
                guard !Task.isCancelled else { return answer.resume(throwing: CancellationError()) }
                entries.append(Entry(id: id, project: GuideProject(root: project), askers: askers, answer: answer))
                showNext()
            }
        } onCancel: {
            Task { @MainActor in self.withdraw { $0.id == id } }
        }
    }

    /// The person's answer to the card that is up.
    func resolve(confirmed: Bool) {
        guard let shown = pending, let entry = entries.first else { return }
        guard confirmed else { return finish(entry, .success(false)) }
        do {
            try Brief.confirm(in: entry.project, via: "card", now: Date(), expecting: shown.digest)
            finish(entry, .success(true))
        } catch BriefError.changed {
            // Edited while the person read. They agreed to the old text, so show them the new one.
            show(entry, notice: "The brief changed while this card was open. Read it again before you confirm.")
        } catch BriefError.noBrief {
            finish(entry, .failure(BriefError.noBrief))
        } catch {
            pending?.notice = "Couldn’t save the confirmation: \(error.localizedDescription)"
        }
    }

    /// Takes back every request whose project root and askers match, on the card or waiting.
    func withdraw(where isOrphaned: (URL, Set<UUID>) -> Bool) {
        withdraw { isOrphaned($0.project.root, $0.askers) }
    }

    private func withdraw(_ matches: (Entry) -> Bool) {
        for entry in entries.filter(matches) { finish(entry, .failure(CancellationError())) }
    }

    private func finish(_ entry: Entry, _ result: Result<Bool, Error>) {
        entries.removeAll { $0.id == entry.id }
        if pending?.id == entry.id { pending = nil }
        entry.answer.resume(with: result)
        showNext()
    }

    private func showNext() {
        guard pending == nil, let entry = entries.first else { return }
        // Asked twice, or approved another way while it waited: these very bytes are agreed to already.
        if Brief.state(in: entry.project).isConfirmed { return finish(entry, .success(true)) }
        show(entry, notice: nil)
    }

    private func show(_ entry: Entry, notice: String?) {
        guard let data = try? Data(contentsOf: entry.project.briefURL) else {
            return finish(entry, .failure(BriefError.noBrief))
        }
        pending = BriefRequest(id: entry.id, project: entry.project.root, markdown: String(decoding: data, as: UTF8.self),
                               digest: Brief.digest(of: data), notice: notice)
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

extension SessionStore {
    /// The guided project `path` is in, for a request from tab `caller` (nil when no tab is known).
    /// `ownProjectOnly` refuses any project but the caller's own.
    func briefProject(at path: String, caller: UUID? = nil, ownProjectOnly: Bool = false) -> Result<BriefProject, BriefProjectRefusal> {
        let root = Self.guideRoot(of: path)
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

    /// Takes down the cards nobody is waiting for: every tab that may have asked is closed, or the project is.
    func withdrawOrphanedBriefs() {
        briefConfirms.withdraw { root, askers in
            (!askers.isEmpty && !askers.contains(where: sessionExists)) || briefOwners(of: root).isEmpty
        }
    }

    /// The open projects whose brief lives at `root`: the project's own folder, or where one of its
    /// tabs works, since a worktree with its own brief is gated by that one (`StoreGuideGateSeams.projectRoot`).
    private func briefOwners(of root: URL) -> [Repo] {
        repos.filter { repo in
            Self.guideRoot(of: repo.url.path) == root || repo.sessions.contains { Self.guideRoots(of: $0).contains(root) }
        }
    }

    private static func guideRoots(of session: Session) -> [URL] {
        [session.transcriptDirectory, session.workingDirectory].map(guideRoot(of:))
    }

    /// The folder holding `.guide/` at or above `path`, or `path` itself when none does. Symlinks are
    /// resolved because a command reports its folder resolved, and a project may be open through a link.
    private static func guideRoot(of path: String) -> URL {
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let root = GuideProject.locate(from: folder)?.root ?? folder
        return URL(fileURLWithPath: root.resolvingSymlinksInPath().path, isDirectory: true)
    }
}

// MARK: - Text

enum BriefText {
    /// The brief as the card draws it. Line by line, since `Text` runs a full markdown document's
    /// blocks together. Where a link or an image points is spelled out: hidden, the person would
    /// confirm something the card never showed.
    static func rendered(_ markdown: String) -> AttributedString {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line -> AttributedString in
            let marks = line.prefix { $0 == "#" }.count
            guard (1...6).contains(marks), line.dropFirst(marks).first == " " else { return inline(String(line)) }
            var heading = inline(line.dropFirst(marks).trimmingCharacters(in: .whitespaces))
            heading.font = .headline
            return heading
        }
        return lines.dropFirst().reduce(lines.first ?? AttributedString()) { $0 + AttributedString("\n") + $1 }
    }

    private static func inline(_ line: String) -> AttributedString {
        guard var text = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return AttributedString(line) }
        for run in text.runs.reversed() {
            guard let target = (run.link ?? run.imageURL)?.absoluteString,
                  String(text[run.range].characters) != target else { continue }
            text.insert(AttributedString(" (\(target))"), at: run.range.upperBound)
        }
        return text
    }
}

// MARK: - Card

/// The card as a pure function of its request.
struct BriefConfirmCard: View {
    let request: BriefRequest
    let onAnswer: (Bool) -> Void

    /// The text "Confirm" is ready for. It trails the text shown by a moment, so the second click of
    /// a double click cannot confirm a brief that was swapped in under it.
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
                Button("Keep editing") { onAnswer(false) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("brief-confirm-keep-editing")
                // Not the default action: the card comes up on its own, and a Return meant for the
                // terminal behind it would confirm a brief nobody read.
                Button("Confirm") { onAnswer(true) }
                    .disabled(readable != request.digest)
                    .accessibilityIdentifier("brief-confirm-confirm")
            }
        }
        .padding(16)
        .frame(width: 520, alignment: .leading)
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("brief-confirm-sheet")
        .task(id: request.digest) {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { readable = request.digest }
        }
    }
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
                         onAnswer: queue.resolve(confirmed:))
    }
}
