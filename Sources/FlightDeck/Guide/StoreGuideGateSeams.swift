import FleetKit
import Foundation
import GuideKit
import IntakeKit

/// `GuideGate`'s view of the app: the store, and the two services that read a tab's transcript.
///
/// Weak throughout. The store owns the gate, the gate owns this, and both services hold the store.
@MainActor
final class StoreGuideGateSeams: GuideGateSeams {
    private weak var store: SessionStore?
    private weak var prompts: PromptService?
    private weak var timeline: TimelineService?
    /// The last follow-up sent to each tab, which is how a queued one is named to the store.
    private var followUps: [UUID: UUID] = [:]

    init(store: SessionStore, prompts: PromptService, timeline: TimelineService) {
        self.store = store
        self.prompts = prompts
        self.timeline = timeline
    }

    // MARK: The tab

    func isGuidedTab(_ id: UUID) -> Bool { guidedSession(id).map { !$0.isSwarmWorker } ?? false }
    func isGuidedWorker(_ id: UUID) -> Bool { guidedSession(id)?.isSwarmWorker ?? false }

    private func guidedSession(_ id: UUID) -> Session? {
        guard let store, let session = store.session(for: id),
              store.preferences?.isGuided(project: session.workingDirectory) ?? false else { return nil }
        return session
    }

    /// From where the agent works first, as the guide hooks do, so a worktree with its own brief is
    /// held to that one. A worktree outside the project with none falls back to the project's. Never
    /// above the project, where a brief is some other project's.
    func projectRoot(of id: UUID) -> URL? {
        guard let session = store?.session(for: id) else { return nil }
        return GuideProject.locate(from: URL(fileURLWithPath: session.transcriptDirectory, isDirectory: true),
                                   ceiling: URL(fileURLWithPath: session.workingDirectory, isDirectory: true))?.root
    }

    func workspace(of id: UUID) -> GuideWorkspace? {
        guard let session = store?.session(for: id) else { return nil }
        return GuideWorkspace(root: Self.root(project: session.workingDirectory, directory: session.transcriptDirectory),
                              directory: session.transcriptDirectory)
    }

    /// `project`, unless the agent works in a git worktree of it: then the worktree, which may be
    /// anywhere on the disk. Another repository is not one, however the agent came to be there.
    static func root(project: String, directory: String) -> String {
        /// `path` with its links followed. Git can be told to write relative ones.
        func real(_ path: String, from folder: String = "/") -> String {
            URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: URL(fileURLWithPath: folder, isDirectory: true))
                .resolvingSymlinksInPath().path
        }
        func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }
        func checkout(above path: String) -> String? {
            var folder = real(path)
            while !FileManager.default.fileExists(atPath: folder + "/.git") {
                guard folder != "/" else { return nil }
                folder = parent(folder)
            }
            return folder
        }
        /// The folder a worktree's `.git` file names: `<repository>/.git/worktrees/<name>`.
        func gitFolder(_ checkout: String) -> String? {
            guard let text = try? String(contentsOfFile: checkout + "/.git", encoding: .utf8), text.hasPrefix("gitdir:") else { return nil }
            return real(String(text.dropFirst("gitdir:".count)), from: checkout)
        }
        guard let here = checkout(above: directory), let own = gitFolder(here), let main = checkout(above: project),
              // Either may be the worktree: a project can be opened at one, and work move to its sibling.
              parent(own) == gitFolder(main).map(parent) ?? real(main + "/.git/worktrees"),
              // Git's own note of where the worktree is. A `.git` file alone could have been written by anyone.
              let back = try? String(contentsOfFile: own + "/gitdir", encoding: .utf8), parent(real(back, from: own)) == here,
              // The project's own folder, which may be a part of its checkout.
              main != here else { return project }
        return here
    }

    func agent(of id: UUID) -> AgentID? { store?.agent(of: id) }
    func isIdle(_ id: UUID) -> Bool { store?.status(for: id)?.activity == .idle }

    // MARK: The last reply

    func lastReply(of id: UUID) async -> String? {
        let page = await timeline?.page(session: id, agent: nil, anchor: .latest, limit: TimelineLimits.defaultLimit)
        guard case .success(let page)? = page else { return nil }
        return Self.closingReply(in: page.items)
    }

    /// The reply the turn ended on; nil when a tool call or an error follows it. Such a turn was cut
    /// short, and for agy this is the only sign that the person pressed Esc.
    static func closingReply(in items: [TimelineItem]) -> String? {
        guard let reply = SpokenText.lastReply(in: items),
              let last = items.lastIndex(where: { $0.kind == .assistantText }),
              !items[(last + 1)...].contains(where: {
                  $0.kind == .toolCall || $0.kind == .toolResult || ($0.kind == .systemNotice && $0.body.isError)
              })
        else { return nil }
        return reply
    }

    // MARK: Whose turn it is

    /// The end of a transcript, or nil when it cannot be opened. A seam, like `PromptService.tail`.
    var transcript: @Sendable (URL) -> [SourceLine]? = { TranscriptPager.page(url: $0, anchor: .latest, limit: 1024)?.lines }

    func turnOrigin(of id: UUID) async -> TurnOrigin? {
        guard case .file(let agent, let url)? = store?.timelineSource(of: id) else { return nil }
        let transcript = self.transcript
        return await Task.detached(priority: .utility) { transcript(url).map { Self.origin(in: $0, agent: agent) } }.value
    }

    nonisolated static func origin(in lines: [SourceLine], agent: AgentID) -> TurnOrigin {
        var hasFollowUp = false, hookAsked = false, grokStops: Set<String> = []
        for line in lines.reversed() {
            if !hookAsked { hookAsked = hookAskedForTheStep(in: line.text, agent: agent, grokStops: &grokStops) }
            for item in agent.timelineItems(inLine: line.text, at: line.offset).reversed() where item.kind == .userTurn {
                // The answer to the brief card, passed on. It carries the prefix but redirects nothing, and
                // all the work comes after it: counted as the redirect, it would leave the gate silent.
                if BriefAnswer.isTold(item.body.text) { continue }
                if item.body.text.hasPrefix(GuideGate.followUpPrefix) {
                    hasFollowUp = true
                } else if isThePersons(item.body.text, record: line.text, agent: agent) {
                    return TurnOrigin(person: item.id, hasFollowUp: hasFollowUp, hookAskedForTheStep: hookAsked)
                }
            }
        }
        return TurnOrigin(person: nil, hasFollowUp: hasFollowUp, hookAskedForTheStep: hookAsked)
    }

    /// Whether `record` is the agent's note that its own stop hook (`fd-guide hook stop-gate`) sent a turn
    /// back for a step. Each agent names the hook in the record, so a reason quoted in a reply or read from
    /// a file is not one. Claude and codex keep the reason they were given.
    ///
    /// grok's stream may hold only that the hook ran. A hook that blocked runs again when the same prompt
    /// ends, so twice for one prompt is a block, for whatever reason. agy and OpenCode have no such hook.
    private nonisolated static func hookAskedForTheStep(in record: String, agent: AgentID, grokStops: inout Set<String>) -> Bool {
        let names: [String]
        switch agent {
        case .claude: names = ["Stop hook feedback:", #""hook_blocking_error""#]
        case .codex: names = ["hook_prompt"]
        case .grok: names = [#""hook_annotation""#]
        default: return false
        }
        if names.contains(where: record.contains) {
            // A question's reason asks for the line too, for what only the person can know.
            return GuideGate.stepRules.union([.question]).contains { TurnJudge.reasons[$0].map(record.contains) ?? false }
        }
        guard agent == .grok, record.contains(#""hook_execution""#), record.contains("flightdeck-guide"),
              let fields = (try? JSONSerialization.jsonObject(with: Data(record.utf8))) as? [String: Any],
              let update = (fields["params"] as? [String: Any])?["update"] as? [String: Any],
              update["event_name"] as? String == "stop", let prompt = update["prompt_id"] as? String else { return false }
        return !grokStops.insert(prompt).inserted
    }

    /// Whether a message the agent was given is one the person sent. The timeline calls every one a
    /// user turn, which is right for a reader; here each of the others would start a new count.
    private nonisolated static func isThePersons(_ text: String, record: String, agent: AgentID) -> Bool {
        // Flight Deck's own nudges, after an interrupted turn or a move.
        if text == "Keep going" || text.hasPrefix("Keep going. Flight Deck just moved ") { return false }
        // What Flight Deck types into a tab with no inbox of its own, and its nudges and wakes of a swarm's agent.
        if text.hasPrefix(DeliveryPlanner.noticePrefix) || text.hasPrefix(LeaseKeeper.ownPrefix) { return false }
        // The first message of a project's first conversation, for an agent with no command for it.
        if text == GuideLaunch.openingWords { return false }
        // And its notices about messages between agents, which say so themselves.
        if text.hasPrefix(PeerMessageEnvelope.transportNoticeHeader) { return false }
        // What a harness writes in the person's name is tagged. A person's message that opens with a tag
        // only costs a redirect.
        if text.hasPrefix("<") { return false }
        guard agent == .claude else { return true }
        // Written for the gate's own Escape too, so counting it would undo every dismissal.
        if text.hasPrefix("[Request interrupted by user") { return false }
        // Claude says who sent each message: `human`, `task-notification` and others. Older ones do not.
        let fields = (try? JSONSerialization.jsonObject(with: Data(record.utf8))) as? [String: Any]
        let origin = fields?["origin"] ?? (fields?["attachment"] as? [String: Any])?["origin"]
        return ((origin as? [String: Any])?["kind"] as? String).map { $0 == "human" } ?? true
    }

    // MARK: Dialogs

    /// Not one read off the screen: those are the agent's menus and sign-ins, opened by the person.
    func openCall(of id: UUID) -> String? {
        guard let store, let call = store.openPromptCalls[id], !ScreenPromptID.isScreenDerived(call),
              store.agent(of: id) != .codex || store.codexAsksQuestion(call, in: id) else { return nil }
        return call
    }

    func openPrompt(of id: UUID) -> OpenPrompt? {
        guard case .success(let open)? = prompts?.openPrompt(inSession: id) else { return nil }
        return open
    }

    func pendingCalls(for open: OpenPrompt, in id: UUID) -> [PendingToolCall] {
        prompts?.pendingCalls(for: open, inSession: id) ?? []
    }

    /// Through the phone's path, which derives the dialog again and refuses any other call. Not
    /// `SessionStore.abortPrompt` for a question: that one is for a dialog this Mac cannot name, and
    /// refuses the rest.
    func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in id: UUID) -> Bool {
        guard let store, let prompts else { return false }
        let result = prompts.answer(session: id, agent: store.openPromptAgents[id], call: open.callID,
                                    answer: answer, token: UUID())
        if case .success = result { return true }
        return false
    }

    func dialogReleased(_ id: UUID) { store?.deliverHeldNotification(for: id) }

    // MARK: Follow-ups

    func hasQueuedPrompt(_ id: UUID) -> Bool { store?.hasQueuedPrompt(for: id) ?? false }

    func submitFollowUp(_ text: String, to id: UUID) -> Bool {
        let token = UUID()
        switch store?.submitPrompt(text, token: token, to: id) {
        case .sent?, .queued?:
            followUps[id] = token
            return true
        default:
            return false
        }
    }

    func withdrawFollowUp(from id: UUID) -> Bool {
        guard let token = followUps[id], store?.withdrawUntypedPrompt(token, from: id) == true else { return false }
        followUps[id] = nil
        return true
    }
}

// MARK: - The stage

/// The same view of the app for a tab's stage. What it adds is asked on every beat, so it wakes no
/// sleeping tab, and reads a transcript only when a turn has ended or a new dialog is up.
extension StoreGuideGateSeams: GuideStageSeams {
    func status(of tab: UUID) -> SessionStatus? { store?.status(for: tab) }
    func draft(of tab: UUID, fresh: Bool) -> String? { store?.composerDraft(of: tab, fresh: fresh) }
    func showsSetupScreen(_ tab: UUID) -> Bool { store?.showsSetupScreen(for: tab) ?? false }
    func trouble(of tab: UUID) -> GuideStage.Trouble? { store?.apiErrors[tab].map { $0.isLoginExpired ? .signedOut : .failed } }
    func asksToTrustNewFolder(_ tab: UUID) -> Bool { store?.asksToTrustNewFolder(tab) ?? false }
    func planIsNamed(_ name: String, in tab: UUID) { store?.planIsNamed(name, in: tab) }
    func gateHasDialog(_ tab: UUID) -> Bool { store?.guideGate?.isHandlingDialog(tab) ?? false }

    func dialogCall(of tab: UUID) -> String? { store?.openPromptCalls[tab] }

    /// A dialog read off the screen comes with its words; every other is in the transcript.
    func dialog(of tab: UUID) -> OpenPrompt? { store?.openPromptOffers[tab] ?? openPrompt(of: tab) }

    func filesRoot(of tab: UUID) -> URL? {
        guard let root = projectRoot(of: tab) ?? workspace(of: tab).map({ URL(fileURLWithPath: $0.root, isDirectory: true) }),
              root.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL else { return nil }
        return root
    }

    func stop(_ tab: UUID) -> Bool { store.map { $0.interruptSession(tab) == nil } ?? false }

    func say(_ text: String, to tab: UUID) -> Bool {
        guard let sent = store?.submitPrompt(text, token: UUID(), to: tab) else { return false }
        return sent.errorCode == nil
    }

    func isAsked(_ project: URL) -> Bool { store?.briefConfirms.isAsked(project) ?? false }
    func approve(_ project: URL, digest: String, on tab: UUID) throws { try store?.briefConfirms.approve(project, digest: digest, on: tab) }
    func keepOldPlan(_ project: URL, over digest: String, on tab: UUID) throws {
        try store?.briefConfirms.keepOldPlan(project, over: digest, on: tab)
    }
}
