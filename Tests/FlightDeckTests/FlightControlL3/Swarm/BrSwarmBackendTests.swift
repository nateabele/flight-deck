import XCTest
import IntakeKit
@testable import FlightDeck

/// The backend is argv and nothing else, so these pin the exact argv each swarm action runs — a
/// claim that dropped `--actor` would claim as whoever br thinks the shell is — and that every
/// read degrades rather than throws.
@MainActor
final class BrSwarmBackendTests: XCTestCase {
    private let project = URL(fileURLWithPath: "/tmp/p", isDirectory: true)

    private func fixture(_ name: String) throws -> String {
        String(decoding: try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: "json", subdirectory: "Fixtures/FlightControlL3/Swarm"))), as: UTF8.self)
    }

    func testReadyTasksJoinsThreeReads() async throws {
        let fake = MultiRunner()
        fake.responses["br ready --json"] = (try fixture("br-ready"), 0)
        fake.responses["br scheduler --format"] = (try fixture("br-scheduler"), 0)
        fake.responses["br list --status"] = (try fixture("br-list-open"), 0)
        let tasks = try await BrSwarmBackend(runner: fake).readyTasks(project: project).get()
        XCTAssertEqual(tasks.map(\.id), ["fx-b", "fx-a", "fx-c"])
        XCTAssertTrue(fake.argv.contains(["br", "scheduler", "--format", "json"]))
        XCTAssertTrue(fake.argv.contains(["br", "list", "--status", "open", "--json"]))
        XCTAssertEqual(try tasks[1].block.get()?.model, "gpt-6-sol", "the block from br list reached the task")
    }

    /// A pinned block is binding. Without `br list` every task would look block-less, so a pinned
    /// task would be re-routed and `writeBlock` would overwrite its `agent_context`.
    func testListFailureIsAnErrorNotBlocklessTasks() async throws {
        for listResponse: (String, Int32)? in [nil, ("boom", 1), ("not json", 0)] {
            let fake = MultiRunner()
            fake.responses["br ready --json"] = (try fixture("br-ready"), 0)
            fake.responses["br scheduler --format"] = (try fixture("br-scheduler"), 0)
            fake.responses["br list --status"] = listResponse
            let result = await BrSwarmBackend(runner: fake).readyTasks(project: project)
            guard case .failure = result else { return XCTFail("a failed br list must fail readyTasks: \(String(describing: listResponse))") }
        }
    }

    func testSchedulerFailureDegradesToPriorityOrder() async throws {
        let fake = MultiRunner()
        fake.responses["br ready --json"] = (try fixture("br-ready"), 0)
        fake.responses["br list --status"] = (try fixture("br-list-open"), 0)
        let tasks = try await BrSwarmBackend(runner: fake).readyTasks(project: project).get()
        XCTAssertEqual(tasks.map(\.id), ["fx-c", "fx-a", "fx-b"])
    }

    func testReadyFailureIsAnError() async {
        let result = await BrSwarmBackend(runner: MultiRunner()).readyTasks(project: project)
        guard case .failure = result else { return XCTFail("no ready list is not an empty ready list") }
    }

    func testClaimArgvAndConflict() async throws {
        let fake = MultiRunner()
        fake.responses["br update fx-a"] = (try fixture("br-claim-conflict"), 1)
        let outcome = await BrSwarmBackend(runner: fake).claim("fx-a", actor: "GreenFox", project: project)
        XCTAssertEqual(outcome, .conflict)
        XCTAssertEqual(fake.argv.last, ["br", "update", "fx-a", "--claim", "--actor", "GreenFox", "--json"])
    }

    func testReturnToOpenClearsAssignee() async {
        let fake = MultiRunner()
        fake.responses["br update fx-a"] = ("{}", 0)
        let ok = await BrSwarmBackend(runner: fake).returnToOpen("fx-a", project: project)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.argv.last, ["br", "update", "fx-a", "--status", "open", "--assignee", "", "--actor", "flight-deck"])
    }

    func testStatusAndDetailComeFromShow() async throws {
        let fake = MultiRunner()
        fake.responses["br show fx-a"] = (try fixture("br-show"), 0)
        let backend = BrSwarmBackend(runner: fake)
        let status = await backend.status("fx-a", project: project)
        XCTAssertEqual(status, TaskStatusReading(status: "in_progress", assignee: "BlueLake"))
        let detail = await backend.taskDetail("fx-a", project: project)
        XCTAssertEqual(detail?.acceptance, "- every fixture has a snapshot\n- CI passes")
        XCTAssertEqual(fake.argv.last, ["br", "show", "fx-a", "--json"])
    }

    func testWriteBlockMergesIntoExistingContext() async throws {
        let fake = MultiRunner()
        fake.responses["br update fx-c"] = ("{}", 0)
        let block = ExecutionBlock(kind: "tests", agent: .claude, model: "opus", pool: "claude-subs",
                                   source: AssignmentSource(by: .manual, reason: "override", at: Date(timeIntervalSince1970: 1_790_000_000)),
                                   pinned: true)
        let ok = await BrSwarmBackend(runner: fake).writeBlock(block, task: "fx-c",
                                                               existingContext: #"{"instructions":"keep"}"#, project: project)
        XCTAssertTrue(ok)
        let argv = try XCTUnwrap(fake.argv.last)
        XCTAssertEqual(Array(argv.prefix(4)), ["br", "update", "fx-c", "--agent-context"])
        XCTAssertTrue(argv[4].contains(#""instructions":"keep""#))
        XCTAssertEqual(try ExecutionBlockCodec.decode(agentContext: argv[4]).get(), block)
    }

    func testSetEstimateRunsUpdate() async {
        let fake = MultiRunner()
        fake.responses["br update t-1"] = ("", 0)
        let ok = await BrSwarmBackend(runner: fake).setEstimate("t-1", minutes: 30, project: project)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.argv.last, ["br", "update", "t-1", "--estimate", "30"])
    }

    func testCreateNeedArgv() async throws {
        let fake = MultiRunner()
        fake.responses["br create --title"] = (#"{"id":"p-n1","title":"OpenAI key","status":"deferred"}"#, 0)
        let need = Need(kind: .credential, source: .blocked, evidence: "no key", probe: .env("OPENAI_API_KEY"))
        let id = await BrSwarmBackend(runner: fake).createNeed(title: "OpenAI key", description: "Filed by swarm agent BlueLake on task p-1.",
                                                              need: need, project: project)
        XCTAssertEqual(id, "p-n1")
        let argv = try XCTUnwrap(fake.argv.last)
        let description = NeedBlock.appending(need, to: "Filed by swarm agent BlueLake on task p-1.")
        XCTAssertEqual(argv, ["br", "create", "--title", "OpenAI key", "-t", "task", "--status", "deferred",
                              "-l", "need,need:credential", "--description", description, "--actor", "flight-deck", "--json"])
        XCTAssertEqual(NeedBlock.parse(in: description), need, "the need reads back from the description")

        fake.responses["br create --title"] = ("boom", 1)
        let failed = await BrSwarmBackend(runner: fake).createNeed(title: "x", description: "", need: need, project: project)
        XCTAssertNil(failed)
    }

    func testOpenNeedsReadsDeferredNeedBeads() async {
        let fake = MultiRunner()
        let block = NeedBlock.appending(Need(kind: .infra, source: .declared), to: "Staging")
        let list = try! JSONSerialization.data(withJSONObject: ["issues": [
            ["id": "p-n1", "title": "Staging database", "description": block, "status": "deferred"],
            ["id": "p-n2", "title": "No block", "description": "plain", "status": "deferred"]]])
        fake.responses["br list --status"] = (String(decoding: list, as: UTF8.self), 0)
        let needs = await BrSwarmBackend(runner: fake).openNeeds(project: project)
        XCTAssertEqual(needs, [OpenNeed(id: "p-n1", title: "Staging database", need: Need(kind: .infra, source: .declared))])
        XCTAssertEqual(fake.argv.last, ["br", "list", "--status", "deferred", "-l", "need", "--json"])
    }

    func testTaskStatusesIsOneListOfEveryBead() async {
        let fake = MultiRunner()
        fake.responses["br list --all"] = (#"{"issues":[{"id":"p-1","status":"open"},{"id":"p-2","status":"closed"}]}"#, 0)
        let statuses = await BrSwarmBackend(runner: fake).taskStatuses(project: project)
        XCTAssertEqual(statuses, ["p-1": "open", "p-2": "closed"])
        XCTAssertEqual(fake.argv, [["br", "list", "--all", "--json", "--limit", "0"]])
        fake.responses["br list --all"] = ("boom", 1)
        let failed = await BrSwarmBackend(runner: fake).taskStatuses(project: project)
        XCTAssertNil(failed)
    }

    func testDependencyAndCommentArgv() async {
        let fake = MultiRunner()
        fake.responses["br dep add"] = ("Dependency already exists: p-1 → p-n1", 0)
        fake.responses["br comments add"] = ("", 0)
        let backend = BrSwarmBackend(runner: fake)
        let linked = await backend.addDependency("p-1", on: "p-n1", project: project)
        XCTAssertTrue(linked, "an edge br already has is linked")
        XCTAssertEqual(fake.argv.last, ["br", "dep", "add", "p-1", "p-n1", "--type", "blocks", "--actor", "flight-deck"])
        let commented = await backend.comment("p-1", "Blocked on p-n1: no key", project: project)
        XCTAssertTrue(commented)
        XCTAssertEqual(fake.argv.last, ["br", "comments", "add", "p-1", "Blocked on p-n1: no key", "--actor", "flight-deck"])
    }

    func testDirtyPaths() async {
        let fake = MultiRunner()
        fake.responses["git status --porcelain"] = (" M Sources/A.swift\n?? notes.txt\nR  Old.swift -> New.swift\n", 0)
        let paths = await BrSwarmBackend(runner: fake).dirtyPaths(project: project)
        XCTAssertEqual(paths, ["Sources/A.swift", "notes.txt", "New.swift"])
        XCTAssertEqual(fake.argv.last, ["git", "status", "--porcelain"])
        let none = await BrSwarmBackend(runner: MultiRunner()).dirtyPaths(project: project)
        XCTAssertEqual(none, [], "git that fails lists nothing")
    }

    /// The comment first, since the task may be claimed the moment it is open. `br reopen` keeps the assignee.
    func testReopenCommentsThenOpensThenClearsTheAssignee() async {
        let fake = MultiRunner()
        for argv in ["br comments add", "br reopen fx-a", "br update fx-a"] { fake.responses[argv] = ("{}", 0) }
        let ok = await BrSwarmBackend(runner: fake).reopen("fx-a", comment: "it fails", project: project)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.argv, [["br", "comments", "add", "fx-a", "it fails", "--actor", "flight-deck"], ["br", "reopen", "fx-a", "--actor", "flight-deck"],
                                   ["br", "update", "fx-a", "--status", "open", "--assignee", "", "--actor", "flight-deck"]])
        fake.responses["br reopen fx-a"] = ("no", 1)
        let failed = await BrSwarmBackend(runner: fake).reopen("fx-a", comment: "it fails", project: project)
        XCTAssertFalse(failed)
    }

    func testACreatedTaskIsStampedAndAskedAgainIsTheSame() async throws {
        let fake = MultiRunner(), intake = UUID(), block = SwarmFixtures.block()
        fake.responses["br create --title"] = (#"{"id":"fx-n","title":"t"}"#, 0)
        let id = await BrSwarmBackend(runner: fake).createTask(title: "t", description: "d", block: block, intake: intake, key: "landing-1", project: project)
        XCTAssertEqual(id, "fx-n")
        let stamp = "fd:\(intake.uuidString):landing-1"
        XCTAssertEqual(fake.argv.last, ["br", "create", "--title", "t", "-t", "task", "-p", "1", "--description", "d", "--agent-context",
                                        try ExecutionBlockCodec.encode(block, into: nil), "--external-ref", stamp, "--actor", "flight-deck", "--json"])
        // As br 0.6.0 says it.
        fake.responses["br create --title"] = (#"{"error":{"message":"Configuration error: External reference '\#(stamp)' already exists on issue fx-n"}}"#, 1)
        let again = await BrSwarmBackend(runner: fake).createTask(title: "t", description: "d", block: block, intake: intake, key: "landing-1", project: project)
        XCTAssertEqual(again, "fx-n")
    }

    func testTheBlockComesFromTheTasksOwnRecord() async throws {
        let fake = MultiRunner(), block = SwarmFixtures.block()
        let row = [["id": "fx-a", "agent_context": try ExecutionBlockCodec.encode(block, into: nil)]]
        fake.responses["br show fx-a"] = (String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self), 0)
        fake.responses["br show fx-b"] = (#"[{"id":"fx-b"}]"#, 0)
        let known = await BrSwarmBackend(runner: fake).block(of: "fx-a", project: project), none = await BrSwarmBackend(runner: fake).block(of: "fx-b", project: project)
        XCTAssertEqual(known, block)
        XCTAssertNil(none)
    }

    /// The need of a red main is tried until br gives an id, and the answer to one that was made can be lost.
    func testANeedWithAKeyIsMadeOnce() async {
        let fake = MultiRunner(), need = Need(kind: .signoff, source: .inferred, evidence: "x")
        fake.responses["br create --title"] = (#"{"id":"p-n1","title":"t"}"#, 0)
        let id = await BrSwarmBackend(runner: fake).createNeed(title: "t", description: "", need: need, key: "landing-main-1", project: project)
        XCTAssertEqual(id, "p-n1")
        let at = fake.argv.last?.firstIndex(of: "--external-ref")
        XCTAssertEqual(at.map { fake.argv.last![$0 + 1] }, "flightdeck:landing-main-1")
        XCTAssertNil(IntakeStamp.parse("flightdeck:landing-main-1"), "no intake's task")
        fake.responses["br create --title"] = (#"{"error":{"message":"Configuration error: External reference 'flightdeck:landing-main-1' already exists on issue p-n1"}}"#, 1)
        let again = await BrSwarmBackend(runner: fake).createNeed(title: "t", description: "", need: need, key: "landing-main-1", project: project)
        XCTAssertEqual(again, "p-n1")
    }
}
