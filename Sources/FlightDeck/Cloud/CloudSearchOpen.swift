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
            },
            worktreeExists: { [weak self] path in self?.teleportWorktreeExists(path) ?? false }
        )
    }

    /// `SearchActivation.plan` with everything this store knows: live tabs with their cloud
    /// sessions, the sidebar, for a cloud result its links from the index, and for a local one
    /// the teleport that made it, if any — so it resumes under the owning account.
    func searchActivation(for result: SearchResult) -> SearchActivation.Activation {
        let cloud = result.origin == .cloud
            ? result.conversationID.flatMap(storedCloudSession).map(cloudActivationFacts)
            : nil
        let localLink = result.origin == .cloud
            ? nil
            : result.conversationID.flatMap(UUID.init(uuidString:))
                .flatMap { try? searchIndex?.cloudLink(forLocalConversation: $0) }
        return SearchActivation.plan(
            for: result, openSessions: activeSessionsForSearch, projects: repos.map(\.url.path),
            cloud: cloud, localLink: localLink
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
            switch await teleport(plan, checkout: folder, selecting: selecting) {
            case .success(let id): return .opened(id)
            case .failure(let failure): return .teleportFailed(failure)
            }
        case .select, .resume, .addProjectThenResume:
            // Through the store's directory seam, so a linked resume and the plan above agree on
            // whether its worktree is there.
            return openConversation(activation, directoryExists: teleportWorktreeExists, selecting: selecting)
                .map(SearchOpenOutcome.opened) ?? .notOpened
        }
    }

    /// `openTeleport`, once per cloud session at a time. Preparing the worktree takes a
    /// network fetch, and a second open meanwhile (Return twice, the phone and the desk at
    /// once) would otherwise make a second worktree and a second tab for the same session:
    /// the open-tab check cannot see a tab that does not exist yet. The second open waits for
    /// the first and gets its answer.
    ///
    /// The entry is cleared by the teleport itself when it finishes, whatever its result, so
    /// no caller has to stay around for it; git's network deadline (`ShellGit.networkTimeout`)
    /// is what guarantees it finishes.
    func teleport(
        _ plan: TeleportPlan, checkout: String, selecting: Bool
    ) async -> Result<UUID, TeleportFailure> {
        if let running = teleportsInFlight[plan.cloudID] { return await running.value }
        // The ⌘K panel has closed by now and the tab appears only once git is done, so the
        // wait is at least on record.
        Self.teleportLogger.notice(
            "Teleporting \(CloudSessionSummary.displayTitle(plan.title, id: plan.cloudID, repo: plan.repo), privacy: .private)…"
        )
        let running = Task {
            let result = await openTeleport(plan, checkout: checkout, selecting: selecting)
            teleportsInFlight[plan.cloudID] = nil
            return result
        }
        teleportsInFlight[plan.cloudID] = running
        return await running.value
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
    /// holds only its id — a phone's or the CLI's `search.open`. `listedOwners` picks the
    /// owner, as for the candidates; see `StoredCloudSession.preferredOwner(listed:)`.
    static func cloud(_ stored: StoredCloudSession, listedOwners: Set<String> = []) -> SearchResult {
        let summary = stored.summary
        let path = stored.projectPath ?? ""
        return SearchResult(
            id: "conversation:\(summary.id.rawValue)", kind: .conversation(summary.id.rawValue),
            title: summary.displayTitle,
            projectName: path.isEmpty ? "" : URL(fileURLWithPath: path).lastPathComponent,
            projectPath: path, tier: .transcript, recency: summary.updatedAt,
            highlightedRanges: [], snippet: nil, conversationID: summary.id.rawValue,
            agent: AgentID.claude.rawValue, origin: .cloud, repo: summary.repo,
            branch: summary.branch, cloudState: summary.state.rawValue,
            accountID: stored.preferredOwner(listed: listedOwners)
        )
    }
}

/// The desk's answer to a teleport with no matched checkout: the user picks a folder. A teleport
/// needs a clone whose remote is the session's repository (`TeleportWorktree.prepare` fetches
/// from it), so any other folder, a non-git one included, sends the user back to the picker
/// or out. The folder is remembered once a teleport into it has opened, so the checkout
/// registry finds it next time.
@MainActor
enum TeleportCheckoutPicker {
    /// The answer to the alert a folder that is not a checkout of the repository raises.
    enum MismatchChoice { case chooseAnother, cancel }

    /// What a picked folder leads to.
    enum Step: Equatable {
        case teleport(String)
        case pickAgain
        case cancel
    }

    /// The parts that put something on screen or run `git`, replaceable so the loop is
    /// testable without either.
    struct Seams {
        var pickFolder: @MainActor (TeleportPlan) -> String?
        var remotes: (String) async -> [String]
        var onMismatch: @MainActor (_ path: String, _ repo: String) -> MismatchChoice
        /// The main checkout a picked folder belongs to; see `CheckoutRegistry.mainCheckout(for:git:)`.
        var mainCheckout: (String) async -> String = { $0 }

        static let live = Seams(
            pickFolder: { plan in
                FolderPicker.choose(
                    prompt: "Teleport",
                    message: "Choose a checkout of \(plan.repo) to open “\(CloudSessionSummary.displayTitle(plan.title, id: plan.cloudID, repo: plan.repo))” in."
                )?.path
            },
            // `git config` per remote read: off the main actor, as for the registry.
            remotes: { path in await Task.detached { ShellGitRemoteReader().remoteURLs(at: path) }.value },
            onMismatch: { path, repo in confirmMismatch(path: path, repo: repo) },
            mainCheckout: { path in
                await Task.detached { CheckoutRegistry.mainCheckout(for: path, git: ShellGitRemoteReader()) }.value
            }
        )
    }

    /// One picker at a time: a second request (a phone tapping twice, or Return while one is
    /// up) is dropped rather than stacking another modal panel behind the first.
    private static var isShowing = false

    static func choose(for plan: TeleportPlan, store: SessionStore, selecting: Bool) {
        guard !isShowing else { return }
        isShowing = true
        NSApp?.activate(ignoringOtherApps: true)
        Task { @MainActor in
            defer { isShowing = false }
            await run(plan, store: store, selecting: selecting, seams: .live)
        }
    }

    /// Picks until a folder is usable or the user cancels, then teleports from its main
    /// checkout — unless the session got a tab while the picker was up, which is selected.
    static func run(_ plan: TeleportPlan, store: SessionStore, selecting: Bool, seams: Seams) async {
        while true {
            let picked = seams.pickFolder(plan)
            let remotes = if let picked { await seams.remotes(picked) } else { [String]() }
            switch step(picked: picked, remotes: remotes, repo: plan.repo, onMismatch: { seams.onMismatch($0, plan.repo) }) {
            case .cancel: return
            case .pickAgain: continue
            case .teleport(let picked):
                // The modal ran for as long as the user took: the phone, or a second Return,
                // may have opened this session meanwhile. Planned again, exactly as ⌘K would.
                if let open = store.activeSessionsForSearch.first(where: { $0.cloudSessionID == plan.cloudID }) {
                    _ = store.openConversation(.select(open.id), selecting: selecting)
                    return
                }
                let path = await seams.mainCheckout(picked)
                switch await store.teleport(plan, checkout: path, selecting: selecting) {
                case .success: store.knownProjects?.remember(path)
                case .failure(let failure):
                    store.launchFailureReporter.report(.cloudSession(SessionStore.message(for: failure)))
                }
                return
            }
        }
    }

    /// The decision for one picked folder: a checkout of `repo` is used; anything else asks
    /// whether to choose another folder or stop. It is never used as it is.
    static func step(
        picked: String?, remotes: [String], repo: String, onMismatch: (String) -> MismatchChoice
    ) -> Step {
        guard let picked else { return .cancel }
        if isCheckout(remotes: remotes, of: repo) { return .teleport(picked) }
        return onMismatch(picked) == .chooseAnother ? .pickAgain : .cancel
    }

    /// Whether any of a folder's remotes points at `repo` (`owner/name`).
    nonisolated static func isCheckout(remotes: [String], of repo: String) -> Bool {
        remotes.contains { CheckoutRegistry.normalizedRepo(fromRemoteURL: $0) == repo.lowercased() }
    }

    private static func confirmMismatch(path: String, repo: String) -> MismatchChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "This folder is not a checkout of \(repo)."
        alert.informativeText = "A teleport needs a clone whose remote is \(repo). "
            + "No remote of \(path) is."
        alert.addButton(withTitle: "Choose Another Folder…")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .chooseAnother : .cancel
    }
}
