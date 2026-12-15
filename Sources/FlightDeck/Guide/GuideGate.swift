import FleetKit
import Foundation
import GuideKit
import IntakeKit

/// What `GuideGate` asks of the app. `StoreGuideGateSeams` is the real one.
@MainActor
protocol GuideGateSeams: AnyObject {
    /// A person's tab in a guided project: not a swarm worker's.
    func isGuidedTab(_ id: UUID) -> Bool
    /// A swarm worker's tab in a guided project. It keeps the command policy and loses the gates.
    func isGuidedWorker(_ id: UUID) -> Bool
    /// The folder holding the `.guide/` this tab works under. Reads the disk.
    func projectRoot(of id: UUID) -> URL?
    func agent(of id: UUID) -> AgentID?
    func isIdle(_ id: UUID) -> Bool
    /// Whether a message for this tab is accepted but not typed yet, the gate's own included.
    func hasQueuedPrompt(_ id: UUID) -> Bool
    /// The reply the last turn ended on; nil when it ended on anything else.
    func lastReply(of id: UUID) async -> String?
    /// Whether the last message the agent was given is one of the gate's own. Nil when that message is
    /// too far back to see.
    func turnAnswersFollowUp(_ id: UUID) async -> Bool?
    /// The id of the dialog the last status commit found open, from memory. Nil for a dialog that
    /// is not the agent's own question or permission request.
    func openCall(of id: UUID) -> String?
    /// That dialog in words. Reads the disk.
    func openPrompt(of id: UUID) -> OpenPrompt?
    /// See `AgentOpenPromptReader.pendingCalls`.
    func pendingCalls(for open: OpenPrompt, in id: UUID) -> [PendingToolCall]
    /// Whether the answer was accepted. `.deny` on a question dismisses it.
    func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in id: UUID) -> Bool
    /// Whether the message was accepted, typed now or queued.
    func submitFollowUp(_ text: String, to id: UUID) -> Bool
    func isFollowUpQueued(_ id: UUID) -> Bool
    /// Takes the queued follow-up back. False when none is queued or it is already being typed.
    func withdrawFollowUp(from id: UUID) -> Bool
    /// The gate no longer has this tab's dialog, and the person may still have to answer it. Not
    /// called when the tab left the dialog first.
    func dialogReleased(_ id: UUID)
}

/// Flight Deck's own gate for guided tabs, needing no hook in the agent.
///
/// Once the direction is confirmed, a question put to the person is the agent handing back a choice
/// it was given. So when a guided tab's turn ends on one, the tab gets one message telling the agent
/// to decide; a question dialog is dismissed with the same message; and where the agent has no way
/// to run without permission dialogs, `CommandPolicy` answers them.
///
/// An agent whose own guide hooks already refused the question or the ending leaves nothing here to
/// do: its next stop is clean.
@MainActor
final class GuideGate {
    /// Says who is talking, to the agent and to whoever reads the conversation later.
    static let followUpPrefix = "Flight Deck guide: "
    /// Agents whose permission dialogs the policy answers (no dialog-free launch mode). Claude and
    /// codex run under their own reviewers, so a dialog of theirs is one the reviewer chose to put
    /// to the person, and approving it here would overrule that.
    static let policyAnswered: Set<AgentID> = [.grok, .gemini, .opencode]
    /// How often an answer the screen refuses is tried before the dialog is the person's.
    private static let answerAttempts = 3

    /// A follow-up sent to a tab, until the turn that answers it has ended.
    private struct FollowUp {
        let afterDialog: Bool
        /// Typed into a running turn, which the agent may take into that turn or answer in the next.
        var midTurn: Bool
        /// That running turn is over, so the next one is the follow-up's or the person's. Only the
        /// transcript says which.
        var turnEnded = false
    }

    private enum Outcome { case answered, leftToPerson, refused }

    private let seams: GuideGateSeams
    private let briefState: (URL) -> BriefState
    private let pause: () async -> Void

    /// Tabs sent a follow-up whose turn has not ended yet. Nothing in that turn is redirected, or an
    /// agent that cannot help asking would be answered for ever: one redirect for each turn the
    /// person starts, a dialog and an ending counted alike.
    private var pendingFollowUp: [UUID: FollowUp] = [:]
    /// Tabs whose question was dismissed in the running turn. Counts as the turn's redirect even when
    /// the message was refused.
    private var dismissed: Set<UUID> = []
    /// Turns the person stopped, where the agent said so before it said the turn was over.
    private var interruptedTurns: Set<UUID> = []
    /// Dialogs already dealt with, by call id. A commit names every tab, changed or not, so the same
    /// open dialog is seen many times.
    private var handledCalls: [UUID: Set<String>] = [:]
    private var judging: [UUID: Task<Void, Never>] = [:]
    /// The dialogs the gate has in hand. The call is nil while a new one has not been named yet.
    private var answering: [UUID: (call: String?, task: Task<Void, Never>)] = [:]
    /// The gate's own message is on its way through `submitPrompt`, which reports every message.
    private var submitting = false

    /// `pause` is the wait between seeing something and acting on it. Three things land just after
    /// the status change they belong to: OpenCode's last reply in its mirror, codex's report that the
    /// person pressed Esc, and grok's and agy's permission card on a screen whose call is already
    /// recorded.
    init(seams: GuideGateSeams,
         briefState: @escaping (URL) -> BriefState = { Brief.state(in: GuideProject(root: $0)) },
         pause: @escaping () async -> Void = { try? await Task.sleep(nanoseconds: 1_500_000_000) }) {
        self.seams = seams
        self.briefState = briefState
        self.pause = pause
    }

    // MARK: What the store reports

    /// One commit's transitions. Runs for every tab on every commit, so nothing here reads the disk:
    /// that waits for a turn end or an open dialog of a guided tab.
    func observe(_ transitions: [StatusTransition]) {
        for transition in transitions {
            let id = transition.id, old = transition.old?.activity, new = transition.new?.activity
            // Switched off with a message still queued.
            if pendingFollowUp[id] != nil, !seams.isGuidedTab(id), !seams.isGuidedWorker(id) { dropQueuedFollowUp(id) }
            if new != .waiting { answering.removeValue(forKey: id)?.task.cancel() }
            switch new {
            case nil:
                // The agent is gone, and a message kept for it would reach whatever runs here next.
                if old != nil { forgetTurn(id) }
            case .idle:
                // A turn that ended on a dialog was ended by whoever answered it, and has no reply.
                if old == .busy || old == .waiting {
                    turnEnded(id, hasReply: AccountGuardPolicy.turnEnded(old: transition.old, new: transition.new))
                }
            case .busy, .waiting:
                // Out of `waiting` is the same turn going on, not somebody's new message.
                if old != .busy, old != .waiting { turnStarted(id) }
                if new == .waiting { dialogOpened(id, justNow: old != .waiting) }
            }
        }
    }

    /// The person stopped the agent. Reported after the turn's end by codex and grok, and before it
    /// by OpenCode.
    func turnAborted(_ id: UUID) {
        guard seams.isIdle(id) else {
            interruptedTurns.insert(id)
            return
        }
        judging.removeValue(forKey: id)?.cancel()
        // Not one sent after a dialog: grok reports the gate's own deny as a cancelled turn, and the
        // agent still has to hear why it was refused.
        if pendingFollowUp[id]?.afterDialog == false { dropQueuedFollowUp(id) }
    }

    /// A message for this tab was accepted from somewhere else: the phone, the CLI, another agent.
    func promptAccepted(for id: UUID) {
        guard !submitting else { return }
        judging.removeValue(forKey: id)?.cancel()
        dropQueuedFollowUp(id)
    }

    /// A reopened tab takes the closed one's id and its queue, so nothing may be left under either.
    func tabClosed(_ id: UUID) {
        answering.removeValue(forKey: id)?.task.cancel()
        forgetTurn(id)
        handledCalls[id] = nil
    }

    /// Whether the gate has this tab's dialog in hand, so telling the person about it can wait. It
    /// ends with `dialogReleased`, or with the tab leaving the dialog.
    func isHandlingDialog(_ id: UUID) -> Bool { answering[id] != nil }

    /// Waits for the work `observe` started. For tests.
    func settle() async {
        for task in Array(judging.values) + answering.values.map(\.task) { await task.value }
    }

    // MARK: Turns

    private func turnStarted(_ id: UUID) {
        interruptedTurns.remove(id)
        dismissed.remove(id)
        judging.removeValue(forKey: id)?.cancel()
        // Still queued, so this turn is not the follow-up's. Typed after the person's own message it
        // would answer a turn that is over.
        dropQueuedFollowUp(id)
    }

    private func turnEnded(_ id: UUID, hasReply: Bool) {
        let interrupted = interruptedTurns.remove(id) != nil
        dismissed.remove(id)
        if var sent = pendingFollowUp[id], !sent.turnEnded {
            if seams.isFollowUpQueued(id) {
                // The end of the turn whose dialog was dismissed. The message is typed into an idle
                // tab now, so the next turn is certainly its own.
                sent.midTurn = false
                pendingFollowUp[id] = sent
            } else if sent.midTurn {
                sent.turnEnded = true
                pendingFollowUp[id] = sent
            } else {
                pendingFollowUp[id] = nil
            }
            return
        }
        guard hasReply, !interrupted, seams.isGuidedTab(id) else { return }
        judging[id]?.cancel()
        judging[id] = Task { [weak self, pause] in
            await pause()
            guard let self, !Task.isCancelled else { return }
            await self.judgeReply(of: id)
            guard !Task.isCancelled else { return }
            self.judging[id] = nil
            // Whoever's turn this was, the one before it was the last the old message could be in.
            if self.pendingFollowUp[id]?.turnEnded == true { self.pendingFollowUp[id] = nil }
        }
    }

    private func judgeReply(of id: UUID) async {
        guard briefIsConfirmed(id), await mayRedirect(id), let reply = await seams.lastReply(of: id),
              // No Needs queue to ask yet, so no turn counts as having raised one.
              let verdict = TurnJudge.judge(finalText: reply, raisedNeedThisTurn: false),
              // Asked again: the read was off the main actor, and the person may have typed, queued a
              // message, switched guided mode off or begun amending the brief meanwhile.
              !Task.isCancelled, seams.isIdle(id), seams.isGuidedTab(id), briefIsConfirmed(id)
        else { return }
        followUp(verdict.reason, to: id, afterDialog: false)
    }

    /// Whether the running or just ended turn is one the person started and not yet redirected.
    /// Unknown counts as no: a redirect missed costs one question, and one too many never stops.
    private func mayRedirect(_ id: UUID) async -> Bool {
        guard !dismissed.contains(id) else { return false }
        guard let sent = pendingFollowUp[id] else { return true }
        guard sent.turnEnded else { return false }
        return await seams.turnAnswersFollowUp(id) == false
    }

    private func forgetTurn(_ id: UUID) {
        turnStarted(id)
        pendingFollowUp[id] = nil
    }

    // MARK: Dialogs

    private func dialogOpened(_ id: UUID, justNow: Bool) {
        guard let agent = seams.agent(of: id), mayAnswer(id, agent) else { return }
        guard let call = seams.openCall(of: id) else {
            // Named a moment later, when the transcript catches up with the status. Held until then, or
            // the person is told about a dialog the gate is about to take.
            guard justNow, answering[id] == nil else { return }
            answering[id] = (nil, Task { [weak self, pause] in
                await pause()
                guard let self, !Task.isCancelled else { return }
                self.release(id)
            })
            return
        }
        guard answering[id]?.call != call, handledCalls[id]?.contains(call) != true else { return }
        answering[id]?.task.cancel()
        answering[id] = (call, Task { [weak self, pause] in
            var outcome = Outcome.refused
            for _ in 0..<Self.answerAttempts where outcome == .refused {
                await pause()
                // Cancelled means the tab left the dialog or moved to another one.
                guard let self, !Task.isCancelled else { return }
                outcome = await self.deal(with: call, in: id, agent: agent)
                guard !Task.isCancelled else { return }
            }
            self?.handledCalls[id, default: []].insert(call)
            // Accepted is not landed: a key can be dropped and a server can refuse. The agent leaving
            // the dialog cancels this, and one still there after a while is the person's after all.
            if outcome == .answered {
                for _ in 0..<2 { await pause() }
            }
            guard let self, !Task.isCancelled else { return }
            self.release(id)
        })
    }

    private func release(_ id: UUID) {
        answering[id] = nil
        seams.dialogReleased(id)
    }

    private func mayAnswer(_ id: UUID, _ agent: AgentID) -> Bool {
        seams.isGuidedTab(id) || (Self.policyAnswered.contains(agent) && seams.isGuidedWorker(id))
    }

    /// `.refused` means nothing was sent, as happens while the card is still being drawn.
    ///
    /// Never called again after an accepted answer, landed or not: with several calls open, a second
    /// one could approve the card that replaced the first.
    private func deal(with call: String, in id: UUID, agent: AgentID) async -> Outcome {
        guard seams.openCall(of: id) == call, mayAnswer(id, agent), briefIsConfirmed(id) else { return .leftToPerson }
        guard let open = seams.openPrompt(of: id), open.callID == call else { return .refused }
        switch open {
        case .question:
            // The person's own message, waiting for this dialog to close, will answer it better.
            guard seams.isGuidedTab(id), !seams.hasQueuedPrompt(id), await mayRedirect(id),
                  !Task.isCancelled, seams.openCall(of: id) == call, seams.isGuidedTab(id)
            else { return .leftToPerson }
            guard seams.answer(open, .deny, in: id) else { return .refused }
            dismissed.insert(id)
            followUp(TurnJudge.reasons[.question] ?? "", to: id, afterDialog: true)
            return .answered
        case .permission:
            guard Self.policyAnswered.contains(agent) else { return .leftToPerson }
            switch Self.decide(seams.pendingCalls(for: open, in: id)) {
            case nil:
                return .leftToPerson
            case .allow?:
                return seams.answer(open, .allow, in: id) ? .answered : .refused
            case .deny(let reason)?:
                guard seams.answer(open, .deny, in: id) else { return .refused }
                followUp(reason, to: id, afterDialog: true)
                return .answered
            }
        case .signIn:
            return .leftToPerson
        }
    }

    /// The policy's answer for a dialog that may be showing any of `calls`, or nil to leave it to the
    /// person: having nothing against a call means yes only once the call is known to be read.
    static func decide(_ calls: [PendingToolCall]) -> PolicyDecision? {
        func verdict(_ call: PendingToolCall, _ text: String) -> PolicyDecision {
            CommandPolicy.decide(tool: call.tool, summary: text)
        }
        for call in calls {
            if let denied = (call.commands + call.paths).lazy.map({ verdict(call, $0) }).first(where: { $0 != .allow }) {
                return denied
            }
        }
        // Text that is neither a command nor a path may be a description that quotes one, so the
        // policy's objection to it is a doubt and not a verdict.
        let clear = !calls.isEmpty && calls.allSatisfy { call in
            call.isExplained && call.others.allSatisfy { verdict(call, $0) == .allow }
        }
        return clear ? .allow : nil
    }

    // MARK: Following up

    private func briefIsConfirmed(_ id: UUID) -> Bool {
        seams.projectRoot(of: id).map { briefState($0).isConfirmed } ?? false
    }

    private func followUp(_ reason: String, to id: UUID, afterDialog: Bool) {
        dropQueuedFollowUp(id)
        guard !seams.hasQueuedPrompt(id) else { return }   // the person's own words come first
        submitting = true
        defer { submitting = false }
        let midTurn = !seams.isIdle(id)
        if seams.submitFollowUp(Self.followUpPrefix + reason, to: id) {
            pendingFollowUp[id] = FollowUp(afterDialog: afterDialog, midTurn: midTurn)
        }
    }

    private func dropQueuedFollowUp(_ id: UUID) {
        guard pendingFollowUp[id] != nil, seams.withdrawFollowUp(from: id) else { return }
        pendingFollowUp[id] = nil
    }
}
