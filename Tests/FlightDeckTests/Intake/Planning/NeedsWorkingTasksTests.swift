import IntakeKit
import XCTest
@testable import FlightDeck

/// The Needs inspector before review: the needs of the plan as it stands (`workingTasks`) — the
/// latest round's checkpoint while shaping, else the change set triage proposed.
@MainActor
final class NeedsWorkingTasksTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NeedsWorkingTasksTests-\(UUID())", isDirectory: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makeService() -> IntakeService {
        IntakeService(store: IntakeStore(root: root),
                      triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                      availableModels: .defaults, clock: WatchClock(appIsActive: { false }), runner: nil,
                      inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
    }

    private func seed(_ state: IntakeState, changeSet: ChangeSet? = nil) throws -> Intake {
        var i = Intake(projectPath: "/p", intent: "Plan the thing")
        i.state = state
        i.changeSet = changeSet
        try IntakeStore(root: root).save(i)
        return i
    }

    private func writeCheckpoint(_ id: UUID, _ n: Int, needs: Int) throws {
        let store = TapeStore(intakeDirectory: IntakeStore(root: root).directory(for: id))
        var tape = store.loadTape()
        try store.writeCheckpoint(Checkpoint(id: n, stage: .encode, round: n, major: true, createdAt: NeedsFixtures.observedAt),
                                  files: ["changeset.json": try NeedsFixtures.changeSet(needs: needs).encoded(),
                                          "graph.json": try IntakeJSON.encoder.encode(GraphSnapshot())],
                                  into: &tape)
        try store.saveTape(tape)
    }

    private func items(_ svc: IntakeService, _ id: UUID) -> [NeedItem] {
        svc.workingTasks(id).map { NeedQueue.items(tasks: $0, live: nil) } ?? []
    }

    func testAShapingIntakeShowsTheNeedsOfItsLatestCheckpoint() throws {
        let seeded = try seed(.shaping)
        try writeCheckpoint(seeded.id, 1, needs: 2)
        let svc = makeService()

        let found = items(svc, seeded.id)
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(NeedQueue.unmetCount(found), 2)
        XCTAssertEqual(Set(found.map(\.need.source)), [.declared, .inferred])

        try writeCheckpoint(seeded.id, 2, needs: 3)
        XCTAssertEqual(items(svc, seeded.id).count, 3, "a round that finishes adds its needs")
    }

    func testAnIntakeBeforeShapingReadsTheTriageChangeSet() throws {
        let seeded = try seed(.awaitingChoice, changeSet: NeedsFixtures.changeSet(needs: 2))
        XCTAssertEqual(items(makeService(), seeded.id).count, 2)
    }

    func testNoChangeSetMeansNoTasksYet() throws {
        let shaping = try seed(.shaping)
        let awaiting = try seed(.awaitingChoice)
        let svc = makeService()
        XCTAssertNil(svc.workingTasks(shaping.id))
        XCTAssertNil(svc.workingTasks(awaiting.id))
    }
}
