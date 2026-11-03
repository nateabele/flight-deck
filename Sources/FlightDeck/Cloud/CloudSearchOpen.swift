import AppKit
import FleetKit
import Foundation
import IntakeKit

/// What `SessionStore.activate(_:checkout:selecting:)` did with a plan.
enum SearchOpenOutcome: Equatable {
    /// A tab was opened, resumed, teleported or selected.
    case opened(UUID)
    /// A select or resume that filed nothing. `openConversation` has already reported why.
    case notOpened
    /// A teleport with no checkout to run in: someone has to choose a folder.
    case needsCheckout(TeleportPlan)
    /// Planning refused; the message says why. One of `SearchActivation`'s named messages.
    case refused(String)
    /// `openTeleport` opened nothing, or nothing usable.
    case teleportFailed(TeleportFailure)
}

/// ⌘K Return and a client's `search.open` both plan and open through here, so a cloud result
/// resolves the same way from the desk, the phone and the CLI.
extension SessionStore {
    /// Every tab as `SearchActivation.plan` sees it. `cloudSessionID` is what makes a second
    /// Return on a cloud result select the teleport tab the first one opened.
    var activeSessionsForSearch: [SearchActivation.ActiveSession] {
        repos.flatMap(\.sessions).map {
            SearchActivation.ActiveSession(
                id: $0.id, conversationID: $0.pinnedConversationID, cloudSessionID: $0.cloudSessionID
            )
        }
    }

    /// The indexed cloud session `id` names, or nil when there is none (or no index).
    func storedCloudSession(_ id: String) -> StoredCloudSession? {
        ((try? searchIndex?.cloudSessions()) ?? []).first { $0.summary.id.rawValue == id }
    }

    /// Whether claude has written the local transcript of one teleport of a cloud session:
    /// `<the link account's projects root>/<encoded worktree>/<local id>.jsonl`, the path
    /// `teleportTranscriptExists` checks for the tab itself, through the same seam.
    func cloudLinkTranscriptExists(_ link: CloudLink) -> Bool {
        let account = link.accountID == Self.builtInClaudeAccountID ? nil : UUID(uuidString: link.accountID)
        return transcriptFileExists(ClaudeSession.transcriptURL(
            sessionID: link.localConversationID, workingDirectory: link.worktreePath,
            projectsRoot: transcriptsRoot(forAccount: account)
        ))
    }

    /// What the index knows about a cloud result beyond the result itself. Without it, a
    /// session already teleported here and current would teleport again instead of resuming.
    func cloudActivationFacts(for stored: StoredCloudSession) -> SearchActivation.CloudActivationFacts {
        let links = stored.links
        return SearchActivation.CloudActivationFacts(
            links: links, updatedAt: stored.summary.updatedAt,
            transcriptExists: { [weak self] local in
                guard let self, let link = links.first(where: { $0.localConversationID == local })
                else { return false }
                return self.cloudLinkTranscriptExists(link)
            }
        )
    }

    /// `SearchActivation.plan` with everything this store knows: live tabs with their cloud
    /// sessions, the sidebar, and, for a cloud result, its links from the index.
    func searchActivation(for result: SearchResult) -> SearchActivation.Activation {
        let cloud = result.origin == .cloud
            ? result.conversationID.flatMap(storedCloudSession).map(cloudActivationFacts)
            : nil
        return SearchActivation.plan(
            for: result, openSessions: activeSessionsForSearch, projects: repos.map(\.url.path),
            cloud: cloud
        )
    }

    /// Acts on a plan. A teleport runs in `checkout` when given, else in the plan's matched
    /// checkout; with neither it comes back `.needsCheckout` for the caller to resolve. A
    /// refusal is handed back, not reported: the desk shows it, a client gets a code.
    func activate(
        _ activation: SearchActivation.Activation, checkout: String? = nil, selecting: Bool = true
    ) async -> SearchOpenOutcome {
        switch activation {
        case .refuse(let message):
            return .refused(message)
        case .teleport(let plan):
            guard let folder = checkout ?? plan.checkout else { return .needsCheckout(plan) }
            switch await openTeleport(plan, checkout: folder, selecting: selecting) {
            case .success(let id): return .opened(id)
            case .failure(let failure): return .teleportFailed(failure)
            }
        case .select, .resume, .addProjectThenResume:
            return openConversation(activation, selecting: selecting).map(SearchOpenOutcome.opened) ?? .notOpened
        }
    }

    /// ⌘K Return on `result`. Every failure reaches the user through `launchFailureReporter`;
    /// a teleport with no checkout goes to `chooseCheckout`.
    func openSearchResult(_ result: SearchResult, chooseCheckout: (TeleportPlan) -> Void) async {
        switch await activate(searchActivation(for: result)) {
        case .opened, .notOpened: break
        case .needsCheckout(let plan): chooseCheckout(plan)
        case .refused(let message): launchFailureReporter.report(.cloudSession(message))
        case .teleportFailed(let failure): launchFailureReporter.report(.cloudSession(Self.message(for: failure)))
        }
    }

    static func message(for failure: TeleportFailure) -> String {
        switch failure {
        case .accountUnavailable: SearchActivation.accountNotSignedIn
        case .worktree(let why): "Could not make a worktree for this cloud session: \(why)"
        case .launch: "Could not start a tab for this cloud session."
        }
    }
}

extension SearchResult {
    /// A cloud session as the row `SearchCandidates.build` makes of it, for a caller that
    /// holds only its id — a phone's or the CLI's `search.open`.
    static func cloud(_ stored: StoredCloudSession) -> SearchResult {
        let summary = stored.summary
        let path = stored.projectPath ?? ""
        return SearchResult(
            id: "conversation:\(summary.id.rawValue)", kind: .conversation(summary.id.rawValue),
            title: summary.title,
            projectName: path.isEmpty ? "" : URL(fileURLWithPath: path).lastPathComponent,
            projectPath: path, tier: .transcript, recency: summary.updatedAt,
            highlightedRanges: [], snippet: nil, conversationID: summary.id.rawValue,
            agent: AgentID.claude.rawValue, origin: .cloud, repo: summary.repo,
            branch: summary.branch, cloudState: summary.state.rawValue,
            accountID: stored.owners.first
        )
    }
}

/// The desk's answer to a teleport with no matched checkout: the user picks a folder. One that
/// is not a checkout of the session's repository is used only after a warning; the choice is
/// remembered, so the checkout registry finds it next time.
@MainActor
enum TeleportCheckoutPicker {
    static func choose(for plan: TeleportPlan, store: SessionStore, selecting: Bool) {
        NSApp?.activate(ignoringOtherApps: true)
        guard let folder = FolderPicker.choose(
            prompt: "Teleport",
            message: "Choose a checkout of \(plan.repo) to open “\(plan.title)” in."
        ) else { return }
        let path = folder.path
        Task { @MainActor in
            // `git config` per remote read: off the main actor, as for the registry.
            let remotes = await Task.detached { ShellGitRemoteReader().remoteURLs(at: path) }.value
            guard isCheckout(remotes: remotes, of: plan.repo) || confirmMismatch(path: path, repo: plan.repo)
            else { return }
            store.knownProjects?.remember(path)
            if case .failure(let failure) = await store.openTeleport(plan, checkout: path, selecting: selecting) {
                store.launchFailureReporter.report(.cloudSession(SessionStore.message(for: failure)))
            }
        }
    }

    /// Whether any of a folder's remotes points at `repo` (`owner/name`).
    nonisolated static func isCheckout(remotes: [String], of repo: String) -> Bool {
        remotes.contains { CheckoutRegistry.normalizedRepo(fromRemoteURL: $0) == repo.lowercased() }
    }

    private static func confirmMismatch(path: String, repo: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "This folder is not a checkout of \(repo)."
        alert.informativeText = "None of the remotes of \(path) points at \(repo)."
        alert.addButton(withTitle: "Use anyway")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
