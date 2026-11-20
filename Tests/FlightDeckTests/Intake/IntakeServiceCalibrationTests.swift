import XCTest
import IntakeKit
@testable import FlightDeck

@MainActor
final class IntakeServiceCalibrationTests: XCTestCase {
    private var root: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeServiceCalibrationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// A released intake that created `count` tasks, each estimated 10 minutes and closed after 20
    /// by its swarm: returns the intake and the swarm's log.
    private func releasedIntake(project: String, prefix: String, count: Int,
                                store: IntakeStore) throws -> (Intake, [SwarmLogEntry]) {
        var intake = Intake(projectPath: project, intent: "Ship \(prefix)")
        intake.state = .released
        let swarm = UUID()
        intake.swarmIDs = [swarm]
        var ops: [ChangeOp] = []
        var idMap: [String: String] = [:]
        var changes: [EstimateChange] = []
        var log: [SwarmLogEntry] = []
        for n in 1...count {
            let bead = "\(prefix)-\(n)"
            ops.append(.createBead(NewBead(tempId: "n\(n)", title: "Task \(n)", description: "d", taskKind: "ui")))
            idMap["n\(n)"] = bead
            changes.append(EstimateChange(task: bead, from: nil, to: 10, source: "plan", at: t0))
            let claim = t0.addingTimeInterval(Double(n) * 3600)
            log.append(SwarmLogEntry(at: claim, kind: .claim, task: bead, session: UUID()))
            log.append(SwarmLogEntry(at: claim.addingTimeInterval(20 * 60), kind: .close, task: bead))
        }
        intake.changeSet = ChangeSet(graphObservedAt: t0, ops: ops)
        intake.release = ReleaseRecord(releasedAt: t0, appliedSteps: count, idMap: idMap)
        try store.save(intake)
        try EstimateHistory(intakeDirectory: store.directory(for: intake.id)).append(changes)
        return (intake, log)
    }

    private var clock = Date(timeIntervalSince1970: 1_900_000_000)
    private var logReads = 0

    private func service(_ store: IntakeStore, logs: [UUID: [SwarmLogEntry]]) -> IntakeService {
        let service = IntakeService(store: store, inject: { _, _, _, _ in true }, hasSession: { _, _ in false },
                                    now: { [unowned self] in self.clock })
        service.swarmLogs = { [unowned self] ids in
            self.logReads += 1
            return ids.map { logs[$0] ?? [] }
        }
        return service
    }

    func testCalibrationJoinsHistoryAndActualsAcrossIntakes() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let (b, logB) = try releasedIntake(project: "/p/", prefix: "b", count: 3, store: store)
        let (other, logOther) = try releasedIntake(project: "/elsewhere", prefix: "c", count: 3, store: store)
        let logs = [a.swarmIDs[0]: logA, b.swarmIDs[0]: logB, other.swarmIDs[0]: logOther]

        let calibration = try XCTUnwrap(service(store, logs: logs).calibration(project: "/p"))
        XCTAssertEqual(calibration.sampleCount, 6)
        XCTAssertEqual(calibration.ratio, 2.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(calibration.medianByKind["ui"]), 20, accuracy: 0.001)
    }

    /// A task the review added (`reviewPatch.add`) was released and run like any other: it counts.
    func testATaskAddedInReviewIsASample() throws {
        let store = IntakeStore(root: root)
        var (a, log) = try releasedIntake(project: "/p", prefix: "a", count: 4, store: store)
        a.reviewPatch = ChangeSetPatch(add: [.createBead(NewBead(tempId: "x1", title: "Added", description: "d", taskKind: "ui"))])
        a.release?.idMap["x1"] = "a-x1"
        try store.save(a)
        try EstimateHistory(intakeDirectory: store.directory(for: a.id))
            .append([EstimateChange(task: "a-x1", from: nil, to: 10, source: "review", at: t0)])
        let claim = t0.addingTimeInterval(9 * 3600)
        log += [SwarmLogEntry(at: claim, kind: .claim, task: "a-x1", session: UUID()),
                SwarmLogEntry(at: claim.addingTimeInterval(20 * 60), kind: .close, task: "a-x1")]

        let calibration = try XCTUnwrap(service(store, logs: [a.swarmIDs[0]: log]).calibration(project: "/p"),
                                        "four planned and one added make the five calibration needs")
        XCTAssertEqual(calibration.sampleCount, 5)
    }

    func testTooFewFinishedTasksIsNoCalibration() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        XCTAssertNil(service(store, logs: [a.swarmIDs[0]: logA]).calibration(project: "/p"))
    }

    func testWriteCalibrationWritesTheFileAndRemovesAStaleOne() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let (b, logB) = try releasedIntake(project: "/p", prefix: "b", count: 3, store: store)
        let svc = service(store, logs: [a.swarmIDs[0]: logA, b.swarmIDs[0]: logB])
        let file = store.directory(for: a.id).appendingPathComponent("calibration.json")

        svc.writeCalibration(a.id, project: "/p")
        let written = try IntakeJSON.decoder.decode(EstimateCalibration.self, from: Data(contentsOf: file))
        XCTAssertEqual(written.sampleCount, 6)

        svc.swarmLogs = { _ in [] }
        clock.addTimeInterval(IntakeService.calibrationTTL + 1)
        svc.writeCalibration(a.id, project: "/p")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// The runner start path runs on every tick while the runner is not ready: within the window
    /// it must not read the logs again, nor rewrite an unchanged file.
    func testRepeatedRunnerStartsWithinTheWindowReadTheLogsOnce() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let (b, logB) = try releasedIntake(project: "/p", prefix: "b", count: 3, store: store)
        let svc = service(store, logs: [a.swarmIDs[0]: logA, b.swarmIDs[0]: logB])
        let file = store.directory(for: a.id).appendingPathComponent("calibration.json")

        svc.writeCalibration(a.id, project: "/p")
        let readsAfterFirst = logReads
        XCTAssertGreaterThan(readsAfterFirst, 0)
        let written = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date

        clock.addTimeInterval(IntakeService.calibrationTTL - 1)
        svc.writeCalibration(a.id, project: "/p/")
        XCTAssertEqual(logReads, readsAfterFirst)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, written)

        clock.addTimeInterval(2)
        svc.writeCalibration(a.id, project: "/p")
        XCTAssertEqual(logReads, readsAfterFirst * 2)
    }

    func testAFailedWriteLeavesNoStaleCalibration() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let (b, logB) = try releasedIntake(project: "/p", prefix: "b", count: 3, store: store)
        let svc = service(store, logs: [a.swarmIDs[0]: logA, b.swarmIDs[0]: logB])
        // A non-empty folder where the file goes: it cannot be replaced by a write.
        let file = store.directory(for: a.id).appendingPathComponent("calibration.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try Data().write(to: file.appendingPathComponent("blocker"))

        svc.writeCalibration(a.id, project: "/p")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// 20 released intakes of 30 tasks each, the cost of one uncached `calibration(project:)`.
    func testCalibrationCostOnALargeProject() throws {
        let store = IntakeStore(root: root)
        // The real swarm store, so the cost includes reading and decoding each log file.
        let swarms = SwarmStore(root: root.appendingPathComponent("swarms"))
        for k in 0..<20 {
            let (intake, log) = try releasedIntake(project: "/p", prefix: "i\(k)", count: 30, store: store)
            for entry in log { swarms.append(entry, swarm: intake.swarmIDs[0]) }
        }
        let svc = service(store, logs: [:])
        svc.swarmLogs = { ids in ids.map { swarms.log(swarm: $0) } }
        XCTAssertNotNil(svc.calibration(project: "/p"))
        let runs = 20
        let start = Date()
        for _ in 0..<runs { _ = svc.calibration(project: "/p") }
        let average = Date().timeIntervalSince(start) / Double(runs)
        print("calibration(project:) 20 intakes x 30 tasks: \(String(format: "%.1f", average * 1000)) ms per call")
        XCTAssertLessThan(average, 0.5)
    }
}
