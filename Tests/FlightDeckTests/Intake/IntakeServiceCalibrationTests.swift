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

    private func service(_ store: IntakeStore, logs: [UUID: [SwarmLogEntry]]) -> IntakeService {
        let service = IntakeService(store: store, inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        service.swarmLogs = { ids in ids.map { logs[$0] ?? [] } }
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
        svc.writeCalibration(a.id, project: "/p")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
