import XCTest
import IntakeKit
@testable import FlightDeck

/// A swarm agent that says BLOCKED: puts its task's card in the Blocked state, with the form it
/// asked for, until it starts a new turn; the card's reply goes to its tab; and a relaunch finds
/// the block again from the end of the transcript.
@MainActor
final class SwarmBlockerTests: XCTestCase {
    private let project = FlywheelObserveService.key(SwarmFixtures.project)
    private let form = BlockerForm(fields: [BlockerField(id: "r", label: "Retention", kind: .choice, options: ["1y", "7y"])])

    /// A stopped swarm: no controller, so nothing but the blocker code touches the record.
    private func service(_ rig: SwarmRig, agents: [SwarmAgentRecord]) -> SwarmService {
        rig.store.save([rig.record(state: .stopped, agents: agents)])
        return SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: FakeSwarmSpawner(),
                            host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { [unowned rig] in rig.now })
    }

    func testABlockedIdleAgentBlocksItsTaskWithItsForm() async {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let s = service(rig, agents: [agent, rig.agent("GreenFox", task: "fx-2")])
        s.recordSignals([.blocked("needs a decision"), .blockerForm(form)], session: agent.session)
        await s.settle()
        XCTAssertEqual(s.blockers(project: project), ["fx-1": TaskBlocker(task: "fx-1", session: agent.session, agentName: "BlueLake",
                                                                          summary: "needs a decision", form: form, since: rig.now)])
        rig.host.busy.insert(agent.session)
        XCTAssertEqual(s.blockers(project: project), [:], "a busy agent is working, not waiting")
    }

    func testANewTurnClearsTheBlock() async {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let s = service(rig, agents: [agent])
        s.recordSignals([.blocked("x"), .blockerForm(form)], session: agent.session)
        await s.settle()
        let before = s.revision
        s.agentActivityChanged(agent.session, busy: true)
        XCTAssertEqual(s.blockers(project: project), [:])
        XCTAssertGreaterThan(s.revision, before, "the card hears it")
    }

    func testALaterBlockWithoutAFormDropsTheOldForm() async {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let s = service(rig, agents: [agent])
        s.recordSignals([.blocked("first"), .blockerForm(form)], session: agent.session)
        s.recordSignals([.blocked("second")], session: agent.session)
        await s.settle()
        XCTAssertEqual(s.blockers(project: project)["fx-1"]?.summary, "second")
        XCTAssertNil(s.blockers(project: project)["fx-1"]?.form)
    }

    func testNoTaskOrNoTabIsNoBlocker() async {
        let rig = SwarmRig()
        let idle = rig.agent("BlueLake")
        let gone = rig.agent("GreenFox", task: "fx-2")
        rig.host.existing.remove(gone.session)
        let s = service(rig, agents: [idle, gone])
        s.recordSignals([.blocked("x")], session: idle.session)
        s.recordSignals([.blocked("y")], session: gone.session)
        await s.settle()
        XCTAssertEqual(s.blockers(project: project), [:])
    }

    func testASentReplyClearsTheBlockAndAFailedOneKeepsIt() async {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let s = service(rig, agents: [agent])
        var sent: [(String, UUID)] = []
        var refusal: String? = "The agent's tab isn't running."
        s.sendText = { text, session in sent.append((text, session)); return refusal }
        s.recordSignals([.blocked("x")], session: agent.session)
        await s.settle()

        XCTAssertEqual(s.sendBlockerReply("answers", to: agent.session), "The agent's tab isn't running.")
        XCTAssertNotNil(s.blockers(project: project)["fx-1"], "still waiting: nothing reached it")

        refusal = nil
        XCTAssertNil(s.sendBlockerReply("answers", to: agent.session))
        XCTAssertEqual(sent.map(\.0), ["answers", "answers"])
        XCTAssertEqual(sent.last?.1, agent.session)
        XCTAssertEqual(s.blockers(project: project), [:])
    }

    /// The phone's and the inspector's Send reach the swarm through an optional. A sent reply
    /// answers nil, so `swarm?.sendBlockerReply(…) ?? why` read every reply that got through as
    /// "No swarm is running on this Mac."
    func testASentReplyThroughAnOptionalSwarmIsNotReportedAsAMissingSwarm() async {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let s = service(rig, agents: [agent])
        var refusal: String?
        s.sendText = { _, _ in refusal }
        s.recordSignals([.blocked("x")], session: agent.session)
        await s.settle()

        refusal = "The agent's tab isn't running."
        XCTAssertEqual(SwarmService.sendBlockerReply("answers", to: agent.session, via: s, missing: "none"),
                       "The agent's tab isn't running.")
        refusal = nil
        XCTAssertNil(SwarmService.sendBlockerReply("answers", to: agent.session, via: s, missing: "none"))
        XCTAssertEqual(s.blockers(project: project), [:])
        XCTAssertEqual(SwarmService.sendBlockerReply("answers", to: agent.session, via: nil, missing: "none"), "none")
    }

    private func transcript(_ texts: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("blocker-\(UUID().uuidString).jsonl")
        let lines = try texts.map { text -> String in
            let record: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]]
            return String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testARelaunchSeedsTheBlockFromTheTranscriptOnce() async throws {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let url = try transcript(["Working.", "BLOCKED: set the key\n```fd-blocked\n{\"fields\":[{\"label\":\"I set it\",\"kind\":\"check\"}]}\n```"])
        let s = service(rig, agents: [agent])
        var reads = 0
        s.transcriptURL = { _ in reads += 1; return url }

        XCTAssertEqual(s.blockers(project: project), [:], "the read lands later")
        await s.settle()
        let seeded = try XCTUnwrap(s.blockers(project: project)["fx-1"])
        XCTAssertEqual(seeded.summary, "set the key")
        XCTAssertEqual(seeded.form?.fields.map(\.kind), [.check])
        XCTAssertNotNil(seeded.since, "the transcript's time")
        await s.settle()
        XCTAssertEqual(reads, 1)
    }

    func testTheSeedNeverOverwritesALiveChange() async throws {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let url = try transcript(["BLOCKED: old"])
        let s = service(rig, agents: [agent])
        s.transcriptURL = { _ in url }
        _ = s.blockers(project: project)          // the read starts
        s.recordSignals([.blocked("new")], session: agent.session)
        await s.settle()
        XCTAssertEqual(s.blockers(project: project)["fx-1"]?.summary, "new")

        let rig2 = SwarmRig()
        let agent2 = rig2.agent("BlueLake", task: "fx-1")
        let s2 = service(rig2, agents: [agent2])
        s2.transcriptURL = { _ in url }
        _ = s2.blockers(project: project)
        s2.recordSignals([.blocked("live")], session: agent2.session)
        s2.agentActivityChanged(agent2.session, busy: true)       // and it moved on
        await s2.settle()
        XCTAssertEqual(s2.blockers(project: project), [:], "the old block does not come back")
    }

    func testAnAgentThatSpokePastItsBlockIsNotSeeded() async throws {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let url = try transcript(["BLOCKED: old", "Fixed it; the task is closed."])
        let s = service(rig, agents: [agent])
        s.transcriptURL = { _ in url }
        _ = s.blockers(project: project)
        await s.settle()
        XCTAssertEqual(s.blockers(project: project), [:])
    }

    func testWordsPastTheBlockClearItAndAnIdleEdgeShowsIt() async {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let s = service(rig, agents: [agent])
        rig.host.busy.insert(agent.session)
        s.recordSignals([.blocked("x")], session: agent.session)
        XCTAssertEqual(s.blockers(project: project), [:], "still finishing its turn")
        let before = s.revision
        rig.host.busy.remove(agent.session)
        s.agentActivityChanged(agent.session, busy: false)
        XCTAssertGreaterThan(s.revision, before, "the card re-reads once the agent is idle")
        XCTAssertNotNil(s.blockers(project: project)["fx-1"])
        s.recordSignals([.spoke], session: agent.session)
        XCTAssertEqual(s.blockers(project: project), [:], "it went on past the block")
        let quiet = s.revision
        s.recordSignals([.spoke], session: agent.session)
        XCTAssertEqual(s.revision, quiet, "words with no block to clear publish nothing")
        await s.settle()
    }

    func testABusyAgentIsNotSeededAndAMissingTranscriptIsTriedAgain() async throws {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let url = try transcript(["BLOCKED: old"])
        let s = service(rig, agents: [agent])
        var known: URL?
        s.transcriptURL = { _ in known }
        rig.host.busy.insert(agent.session)
        _ = s.blockers(project: project)
        rig.host.busy.remove(agent.session)
        _ = s.blockers(project: project)          // no file yet
        known = url
        _ = s.blockers(project: project)
        await s.settle()
        XCTAssertEqual(s.blockers(project: project)["fx-1"]?.summary, "old")
    }

    func testATurnBeforeTheSeedMeansNoSeed() async throws {
        let rig = SwarmRig()
        let agent = rig.agent("BlueLake", task: "fx-1")
        let url = try transcript(["BLOCKED: old"])
        let s = service(rig, agents: [agent])
        s.transcriptURL = { _ in url }
        s.agentActivityChanged(agent.session, busy: true)    // answered in the terminal after the relaunch
        _ = s.blockers(project: project)
        await s.settle()
        XCTAssertEqual(s.blockers(project: project), [:])
    }

#if canImport(AppKit)
    func testTheReplyErrorWords() {
        XCTAssertNil(SessionStore.blockerReplyError(.sent))
        XCTAssertNil(SessionStore.blockerReplyError(.queued))
        XCTAssertEqual(SessionStore.blockerReplyError(.unknownSession), "The agent's tab is closed.")
        XCTAssertEqual(SessionStore.blockerReplyError(.rejected(.tooLong)), "The reply is longer than 8000 characters. Shorten it.")
    }
#endif
}
