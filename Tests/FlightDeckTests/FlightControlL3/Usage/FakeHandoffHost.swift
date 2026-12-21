import Foundation
import IntakeKit
@testable import FlightDeck

/// Scriptable `HandoffHost`: answers what it is told and records every side effect, in order.
///
/// `events` is ONE ordered log across every side effect (and the spawn, via `host.noteSpawn()`),
/// because per-effect arrays cannot tell "spawn, then reassign, then carry, then stop" from any
/// other order — the safety property of the hand-off is exactly that order.
@MainActor
final class FakeHandoffHost: HandoffHost {
    var activities: [UUID: SessionActivity] = [:]
    var rateLimited: Set<UUID> = []
    var kinds: [KindID: TaskKind] = [:]
    var reserved: [String]?
    var reassignWarning: String?
    private(set) var events: [String] = []
    private(set) var interrupted: [UUID] = []
    private(set) var confirmations: [HandoffRequest] = []
    private(set) var reassigned: [(task: String, agent: String)] = []
    private(set) var carried: [(old: UUID, new: UUID, task: String)] = []
    private(set) var stopped: [UUID] = []
    private(set) var marked: [(old: UUID, new: UUID)] = []
    private(set) var handoffs: [CompletedHandoff] = []
    private(set) var log: [HandoffLogEntry] = []
    private(set) var notices: [String] = []

    func noteSpawn() { events.append("spawn") }

    /// Sessions whose tab is gone; every other session exists.
    var gone: Set<UUID> = []
    func sessionExists(_ session: SessionRef) -> Bool { !gone.contains(session.id) }

    func activity(of session: SessionRef) -> SessionActivity? { activities[session.id] }
    func isRateLimited(_ session: SessionRef) -> Bool { rateLimited.contains(session.id) }
    var interruptSucceeds = true
    func interrupt(_ session: SessionRef) -> Bool { events.append("interrupt"); interrupted.append(session.id); return interruptSucceeds }
    func requestConfirmation(_ request: HandoffRequest) { events.append("confirm"); confirmations.append(request) }
    func kind(for block: ExecutionBlock, project: URL) -> TaskKind? { kinds[block.kind] }
    func catalogs() async -> AdapterCatalogs { AdapterCatalogs([]) }
    var stack: String?
    func sharedStack(for task: TaskRef) -> String? { stack }
    var worktrees: [String]?
    func ownWorktrees(for task: TaskRef) async -> [String]? { worktrees }
    func reservedFiles(of session: SessionRef) -> [String]? { reserved }
    func reassign(task: TaskRef, to agentName: String) async -> String? {
        events.append("reassign"); reassigned.append((task.id, agentName)); return reassignWarning
    }
    func carryLocks(from old: SessionRef, to new: SessionRef, task: TaskRef) {
        events.append("carry"); carried.append((old.id, new.id, task.id))
    }
    /// Whether the exit command "was delivered"; scripted false to model a tab that refused it.
    var stopDelivered = true
    func stopAgent(_ session: SessionRef) async -> Bool { events.append("stop"); stopped.append(session.id); return stopDelivered }
    func markHandedOff(_ handoff: CompletedHandoff) {
        events.append("mark"); marked.append((handoff.old.id, handoff.new.id)); handoffs.append(handoff)
    }
    func record(_ entry: HandoffLogEntry) { events.append("record:\(entry.outcome.rawValue)"); log.append(entry) }
    func notify(title: String, body: String, session: SessionRef) { events.append("notify"); notices.append(title) }
}
