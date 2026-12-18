import Combine
import FleetKit
import Foundation
import IntakeKit

/// Why an open failed, as the short line the tower says.
struct TowerRefusal: Error, Equatable {
    let line: String
    init(_ line: String) { self.line = line }
}

/// Everything the tower does to the fleet, and nothing else. The executor holds this and never
/// a `SessionStore`, so each action is the same store call a tap makes and a test can drive the
/// whole executor with a fake that scripts activity and refusals.
@MainActor
protocol TowerFleetPort: AnyObject {
    func view() -> TowerFleetView
    func submit(_ text: String, token: UUID, to: UUID) -> SessionStore.PromptDispatch
    func answer(_ answer: PromptAnswer, call: String, in: UUID, token: UUID) async -> SessionStore.AnswerDispatch
    func resolvePlan(_ session: UUID, call: String, approve: Bool, feedback: String?, token: UUID) async -> Bool
    func interrupt(_ session: UUID) -> String?
    func select(_ session: UUID)
    /// Opens a session and names it. The failure carries the spoken line.
    func open(project: String?, agent: String?, name: String?) async -> Result<UUID, TowerRefusal>
    func close(_ session: UUID)
    /// "idle", "busy" or "waiting"; nil when the session has reported no status.
    func activity(of: UUID) -> String?
    /// True once the session's activity is `toBe`; false after `within`, or when it closes.
    func waitForActivity(_ session: UUID, toBe: String, within: Duration) async -> Bool
    /// Calls `handler` after any status or session-list change. The executor re-checks the
    /// prompts it holds then; one handler, replaced by a second call.
    func onFleetChange(_ handler: @escaping @MainActor () -> Void)
}

/// The real port, over the store and the two services the phone's own answers go through.
@MainActor
final class StoreTowerFleetPort: TowerFleetPort {
    private let store: SessionStore
    private let prompts: PromptService
    private let planGates: PlanGateService
    private var changeSink: AnyCancellable?

    init(store: SessionStore, prompts: PromptService, planGates: PlanGateService) {
        self.store = store
        self.prompts = prompts
        self.planGates = planGates
    }

    // MARK: view

    func view() -> TowerFleetView {
        // Sidebar order, so "s1" is the top session; the model is told handles, never ids.
        let all = store.repos.flatMap { repo in repo.sessions.map { (repo.displayName, $0) } }
        var sessions: [TowerFleetView.Session] = []
        for (i, (project, s)) in all.enumerated() {
            let activity = activity(of: s.id) ?? "idle"
            var v = TowerFleetView.Session(id: s.id, handle: "s\(i + 1)", name: s.title, activity: activity,
                                           project: project, agent: s.agent.rawValue)
            v.planCall = planGates.gate(for: s.id)?.callID
            // Only a waiting session has a dialog to read; reading the transcript for an idle
            // one is cost for nothing.
            if activity == "waiting", case .success(let open) = prompts.openPrompt(inSession: s.id) {
                switch open {
                case .question(let call, let questions):
                    v.openCall = call
                    // Several questions, a multi-select or an undrivable one cannot be answered
                    // with one spoken option, so it reports no options and the gate asks the
                    // person to answer at the Mac rather than guess.
                    if questions.count == 1, let q = questions.first, q.unanswerable == nil, !q.multiSelect {
                        v.optionCount = q.options.count
                        v.optionLabels = q.options.map(\.label)
                        // As `FleetProjection` says: a fact about this build's driver.
                        v.acceptsTyped = true
                    } else {
                        v.optionCount = 0
                    }
                case .permission(let call, _, let summary):
                    v.openCall = call
                    v.isPermission = true
                    v.requestSummary = summary
                case .signIn:
                    // A sign-in code is typed by the person, never spoken to a model.
                    break
                }
            }
            sessions.append(v)
        }
        return TowerFleetView(sessions: sessions, projects: store.repos.map(\.displayName))
    }

    // MARK: actions

    func submit(_ text: String, token: UUID, to id: UUID) -> SessionStore.PromptDispatch {
        // Not `voice`: the tower summarises replies itself, so the agent must not be told a
        // phone call is on.
        store.submitPrompt(text, token: token, to: id, voice: false)
    }

    func answer(_ answer: PromptAnswer, call: String, in id: UUID, token: UUID) async -> SessionStore.AnswerDispatch {
        switch prompts.answer(session: id, agent: nil, call: call, answer: answer, token: token, voice: false) {
        case .success: return .dispatched
        case .failure(let e):
            switch e.code {
            case "unknown_session": return .unknownSession
            case "unsupported_agent", "unknown_agent": return .unsupportedAgent
            case "subagent_prompt": return .unanswerable
            case "not_waiting": return .notWaiting
            case "unanswerable": return .unanswerable
            case "prompt_nameable": return .promptNameable
            case "prompt_changed": return .promptChanged
            default: return .unreadableScreen
            }
        }
    }

    func resolvePlan(_ session: UUID, call: String, approve: Bool, feedback: String?, token: UUID) async -> Bool {
        let r = await planGates.resolve(session: session, call: call, approve: approve, feedback: feedback,
                                        token: token, voice: false)
        if case .success = r { return true }
        return false
    }

    func interrupt(_ session: UUID) -> String? { store.interruptSession(session) }

    func select(_ session: UUID) { store.selectSession(session) }

    func close(_ session: UUID) { store.closeSession(session) }

    func open(project: String?, agent: String?, name: String?) async -> Result<UUID, TowerRefusal> {
        let repo: Repo?
        if let project, !project.trimmingCharacters(in: .whitespaces).isEmpty {
            let p = project.trimmingCharacters(in: .whitespaces)
            repo = store.repos.first { $0.displayName.caseInsensitiveCompare(p) == .orderedSame }
            if repo == nil { return .failure(TowerRefusal("I don't know a project called \(p).")) }
        } else {
            // No project said: the one on screen, else the first.
            repo = store.selectedSessionID.flatMap { id in store.repos.first { $0.sessions.contains { $0.id == id } } }
                ?? store.repos.first
        }
        guard let repo else { return .failure(TowerRefusal("There's no project to open it in.")) }

        let id: UUID
        if let agent, !agent.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let which = AgentID(rawValue: agent.trimmingCharacters(in: .whitespaces).lowercased()) else {
                return .failure(TowerRefusal("I don't know an agent called \(agent)."))
            }
            switch await store.createSession(agent: which, in: repo.url.path, selecting: false) {
            case .success(let new): id = new
            case .failure: return .failure(TowerRefusal("I couldn't start \(which.displayName)."))
            }
        } else {
            guard case .success(let new)? = await store.newSession(inProject: repo.id) else {
                return .failure(TowerRefusal("I couldn't open a session in \(repo.displayName)."))
            }
            id = new
        }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            _ = store.rename(id, to: name)
        }
        return .success(id)
    }

    // MARK: waiting

    func activity(of id: UUID) -> String? { store.status(for: id)?.activity.rawValue }

    func waitForActivity(_ session: UUID, toBe: String, within: Duration) async -> Bool {
        if activity(of: session) == toBe { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor [store] in
                // The first element is the current value, so a change between the check above
                // and this subscription is not missed.
                for await statuses in store.$statuses.values {
                    if statuses[session]?.activity.rawValue == toBe { return true }
                    if !store.sessionExists(session) { return false }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: within)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    func onFleetChange(_ handler: @escaping @MainActor () -> Void) {
        // `@Published` fires on willSet; hopping to the next main-queue turn lets the new value
        // land first, or the handler would read the activity from before the change.
        changeSink = store.$statuses.map { _ in () }
            .merge(with: store.$repos.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { handler() } }
    }
}
