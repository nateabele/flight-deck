import XCTest
import FleetKit
@testable import FlightDeck

/// Scripts a fleet: activity and refusals are set by the test, every call is logged in order, and
/// waits finish at once with the answer the test chose, so nothing here sleeps.
@MainActor
final class FakeTowerFleetPort: TowerFleetPort {
    var sessions: [TowerFleetView.Session]
    var projects: [String] = []
    var calls: [String] = []
    var submits: [(text: String, token: UUID, to: UUID)] = []
    var waits: [(toBe: String, within: Duration)] = []
    var submitResult: SessionStore.PromptDispatch = .sent
    var answerResult: SessionStore.AnswerDispatch = .dispatched
    var interruptResult: String?
    /// What `waitForActivity` reports; when true the session is also made idle.
    var waitSucceeds = true
    var openResult: Result<UUID, TowerRefusal> = .failure(TowerRefusal("nope"))
    var changeHandler: (@MainActor () -> Void)?
    var answers: [(PromptAnswer, String)] = []

    init(_ sessions: [TowerFleetView.Session]) { self.sessions = sessions }

    func view() -> TowerFleetView { TowerFleetView(sessions: sessions, projects: projects) }
    func submit(_ text: String, token: UUID, to id: UUID) -> SessionStore.PromptDispatch {
        calls.append("submit"); submits.append((text, token, id)); return submitResult
    }
    func answer(_ answer: PromptAnswer, call: String, in id: UUID, token: UUID) async -> SessionStore.AnswerDispatch {
        calls.append("answer"); answers.append((answer, call)); return answerResult
    }
    func resolvePlan(_ session: UUID, call: String, approve: Bool, feedback: String?, token: UUID) async -> Bool {
        calls.append("plan"); return true
    }
    func interrupt(_ session: UUID) -> String? { calls.append("interrupt"); return interruptResult }
    func select(_ session: UUID) { calls.append("select") }
    func open(project: String?, agent: String?, name: String?) async -> Result<UUID, TowerRefusal> {
        calls.append("open")
        if case .success(let id) = openResult {
            sessions.append(.init(id: id, handle: "s\(sessions.count + 1)", name: name ?? "New", activity: "idle"))
        }
        return openResult
    }
    func close(_ session: UUID) { calls.append("close") }
    func activity(of id: UUID) -> String? { sessions.first { $0.id == id }?.activity }
    func waitForActivity(_ session: UUID, toBe: String, within: Duration) async -> Bool {
        calls.append("wait"); waits.append((toBe, within))
        if waitSucceeds, let i = sessions.firstIndex(where: { $0.id == session }) { sessions[i].activity = toBe }
        return waitSucceeds
    }
    func onFleetChange(_ handler: @escaping @MainActor () -> Void) { changeHandler = handler }

    func setActivity(_ id: UUID, _ a: String) {
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].activity = a }
        changeHandler?()
    }
    func remove(_ id: UUID) {
        sessions.removeAll { $0.id == id }
        changeHandler?()
    }
}
