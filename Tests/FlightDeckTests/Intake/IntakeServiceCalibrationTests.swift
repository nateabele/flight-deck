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
    private func releasedIntake(project: String, prefix: String, count: Int, store: IntakeStore,
                                basis: EstimateBasis? = nil) throws -> (Intake, [SwarmLogEntry]) {
        var intake = Intake(projectPath: project, intent: "Ship \(prefix)")
        intake.state = .released
        intake.estimateBasis = basis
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
            changes.append(EstimateChange(task: bead, from: nil, to: 10, source: "plan", at: t0, basis: basis))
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

    /// Quarry had four finished tasks, one short of the five this once needed, and got nothing.
    func testAFewFinishedTasksAreACalibrationAndNoneIsNot() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let calibration = try XCTUnwrap(service(store, logs: [a.swarmIDs[0]: logA]).calibration(project: "/p"))
        XCTAssertEqual(calibration.sampleCount, 3)
        XCTAssertNil(calibration.machineWide)
        XCTAssertEqual(try XCTUnwrap(calibration.medianMinutes), 20, accuracy: 0.001)
        XCTAssertNil(service(store, logs: [:]).calibration(project: "/p"), "no log, no sample")
    }

    /// A project that has finished nothing yet is calibrated by the machine's other projects.
    func testAProjectWithNoFinishedTasksUsesTheMachinesCalibration() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store, basis: .agentWallTime)
        var fresh = Intake(projectPath: "/new", intent: "Fresh")
        fresh.state = .review
        try store.save(fresh)
        let calibration = try XCTUnwrap(service(store, logs: [a.swarmIDs[0]: logA]).calibration(project: "/new"))
        XCTAssertEqual(calibration.machineWide, true)
        XCTAssertEqual(calibration.sampleCount, 3)
        XCTAssertTrue(calibration.promptBlock.hasPrefix("## Estimate calibration\nOn this machine, tasks estimated as agent time took 2.00×"), calibration.promptBlock)
    }

    // MARK: - The ETA's scale

    func testTheScaleIsTheBuiltInPriorWithNothingMeasured() throws {
        let store = IntakeStore(root: root)
        var fresh = Intake(projectPath: "/new", intent: "Fresh")
        fresh.state = .review
        try store.save(fresh)
        let scaling = service(store, logs: [:]).estimateScale(fresh.id)
        XCTAssertEqual(scaling.legacy.ratio, EstimateScale.builtInRatio, accuracy: 1e-9)
        XCTAssertEqual(scaling.legacy.sampleCount, 0)
        XCTAssertEqual(scaling.agentWallTime.ratio, 1.0, accuracy: 1e-9, "a fresh agent-time plan is read as written")
        XCTAssertEqual(scaling.defaultBasis, .legacy, "an intake with no basis is an old one")
        XCTAssertEqual(scaling.unscaled, [])
    }

    /// A plan made by this build is agent time from the start, and what the old wording measured
    /// (0.07 on Quarry) does not touch it.
    func testLegacySamplesDoNotScaleAFreshAgentTimePlan() throws {
        let store = IntakeStore(root: root)
        let (old, logOld) = try releasedIntake(project: "/p", prefix: "o", count: 4, store: store)
        var fresh = Intake(projectPath: "/p", intent: "Fresh")
        fresh.state = .review
        fresh.estimateBasis = .agentWallTime
        try store.save(fresh)
        let scaling = service(store, logs: [old.swarmIDs[0]: logOld]).estimateScale(fresh.id)
        XCTAssertEqual(scaling.defaultBasis, .agentWallTime)
        XCTAssertEqual(scaling.agentWallTime.ratio, 1.0, accuracy: 1e-9)
        XCTAssertEqual(scaling.agentWallTime.sampleCount, 0)
        XCTAssertEqual(scaling.legacy.sampleCount, 4, "the legacy scale does learn from them")
        XCTAssertGreaterThan(scaling.legacy.ratio, EstimateScale.builtInRatio)
    }

    /// Estimates written under each wording are samples for that wording's scale only.
    func testEachBasisLearnsFromItsOwnTasks() throws {
        let store = IntakeStore(root: root)
        let (old, logOld) = try releasedIntake(project: "/p", prefix: "o", count: 3, store: store)
        let (new, logNew) = try releasedIntake(project: "/p", prefix: "n", count: 3, store: store, basis: .agentWallTime)
        let scaling = service(store, logs: [old.swarmIDs[0]: logOld, new.swarmIDs[0]: logNew]).estimateScale(new.id)
        XCTAssertEqual(scaling.agentWallTime.sampleCount, 3)
        XCTAssertEqual(scaling.legacy.sampleCount, 3)
        XCTAssertGreaterThan(scaling.agentWallTime.ratio, 1.0, "its tasks ran twice their estimates")
        XCTAssertEqual(scaling.basisByTask["n-1"], .agentWallTime)
        XCTAssertNil(scaling.basisByTask["o-1"], "an old intake's line is in its own history")
    }

    /// A legacy intake whose task a newer intake updated, and one a re-estimate rewrote, in one set.
    func testAMixedIntakeKeepsEachTasksOwnBasis() throws {
        let store = IntakeStore(root: root)
        let (old, logOld) = try releasedIntake(project: "/p", prefix: "o", count: 3, store: store)
        try EstimateHistory(intakeDirectory: store.directory(for: old.id)).append([
            EstimateChange(task: "o-1", from: 10, to: 17, source: "intake:\(UUID().uuidString)", at: t0.addingTimeInterval(10), basis: .agentWallTime),
            EstimateChange(task: "o-2", from: 10, to: 12, source: "reestimate:1", at: t0.addingTimeInterval(20), basis: .agentWallTime),
        ])
        let scaling = service(store, logs: [old.swarmIDs[0]: logOld]).estimateScale(old.id)
        XCTAssertEqual(scaling.basisByTask["o-1"], .agentWallTime)
        XCTAssertEqual(scaling.basisByTask["o-3"], .legacy)
        XCTAssertEqual(scaling.unscaled, ["o-2"])
        XCTAssertEqual(scaling.scaled(100, task: "o-3"), 100 * scaling.legacy.ratio, accuracy: 1e-9)
        XCTAssertEqual(scaling.scaled(17, task: "o-1"), 17 * scaling.agentWallTime.ratio, accuracy: 1e-9)
        XCTAssertEqual(scaling.scaled(12, task: "o-2"), 12)
    }

    /// The release records the wording on every line it writes.
    func testReleaseLinesCarryTheIntakesBasis() {
        let step = ApplyStep.create(NewBead(tempId: "n1", title: "t", description: "d", estimateMinutes: 17))
        func lines(_ basis: EstimateBasis?) -> [EstimateChange] {
            IntakeService.estimateChanges(steps: [step], applied: 1, idMap: ["n1": "fd-1"],
                                          ops: [.createBead(NewBead(tempId: "n1", title: "t", description: "d", estimateMinutes: 17))],
                                          stable: [0], reviewEdited: [0: [.estimate]], live: GraphSnapshot(),
                                          intake: UUID(), at: t0, basis: basis)
        }
        XCTAssertEqual(lines(.agentWallTime).map(\.basis), [.agentWallTime], "a review edit inherits it too")
        XCTAssertEqual(lines(nil).map(\.effectiveBasis), [.legacy])
    }

    /// The running swarm's own tasks count most, then the project's other intakes, then the machine's.
    func testTheScaleBlendsTheSwarmThenTheProjectThenTheMachine() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let (b, logB) = try releasedIntake(project: "/p", prefix: "b", count: 3, store: store)
        let (other, logOther) = try releasedIntake(project: "/elsewhere", prefix: "c", count: 3, store: store)
        let svc = service(store, logs: [a.swarmIDs[0]: logA, b.swarmIDs[0]: logB, other.swarmIDs[0]: logOther])
        let scale = svc.estimateScale(a.id).legacy
        XCTAssertEqual(scale.sampleCount, 9)
        let expected = EstimateScale.blend(machine: Array(repeating: .init(kind: nil, estimate: 10, actual: 20), count: 3),
                                           project: Array(repeating: .init(kind: nil, estimate: 10, actual: 20), count: 3),
                                           swarm: Array(repeating: .init(kind: nil, estimate: 10, actual: 20), count: 3))
        XCTAssertEqual(scale.ratio, expected.ratio, accuracy: 1e-9)
        XCTAssertGreaterThan(scale.ratio, EstimateScale.builtInRatio)
    }

    /// An estimate a re-estimate wrote is already agent time: it is not a sample of how long the
    /// planner runs, and the ETA does not scale it.
    func testAReestimatedTaskIsNeitherASampleNorScaled() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        try EstimateHistory(intakeDirectory: store.directory(for: a.id))
            .append([EstimateChange(task: "a-1", from: 10, to: 18, source: "reestimate:1", at: t0.addingTimeInterval(60))])
        let scaling = service(store, logs: [a.swarmIDs[0]: logA]).estimateScale(a.id)
        XCTAssertEqual(scaling.legacy.sampleCount, 2, "a-1's claim came after its re-estimate")
        XCTAssertEqual(scaling.unscaled, ["a-1"])
    }

    func testTheScaleIsReusedWithinItsWindowAndReadAgainAfter() throws {
        let store = IntakeStore(root: root)
        let (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let svc = service(store, logs: [a.swarmIDs[0]: logA])
        _ = svc.estimateScale(a.id)
        let reads = logReads
        clock.addTimeInterval(IntakeService.scaleTTL - 1)
        _ = svc.estimateScale(a.id)
        XCTAssertEqual(logReads, reads)
        clock.addTimeInterval(2)
        _ = svc.estimateScale(a.id)
        XCTAssertGreaterThan(logReads, reads)
    }

    // MARK: - Swarms the intake was not told about

    /// larkOS's intake had `swarmIDs: null` though swarm 479AC403 ran its tasks: it was launched on
    /// 2026-11-06, two weeks before intakes remembered their swarms (2026-11-20). A swarm's log
    /// names the tasks it claimed, so the link is made from that.
    func testASwarmThatClaimedAnIntakesTasksIsLinkedToIt() throws {
        let store = IntakeStore(root: root)
        var (a, logA) = try releasedIntake(project: "/p", prefix: "a", count: 3, store: store)
        let swarm = a.swarmIDs[0]
        a.swarmIDs = []
        try store.save(a)
        let (b, _) = try releasedIntake(project: "/p", prefix: "b", count: 3, store: store)
        let svc = service(store, logs: [swarm: logA])
        XCTAssertNil(svc.calibration(project: "/p"), "unlinked, its tasks are no sample")

        svc.linkSwarms([swarm])
        XCTAssertEqual(svc.intake(a.id)?.swarmIDs, [swarm])
        XCTAssertEqual(svc.intake(b.id)?.swarmIDs.contains(swarm), false, "another intake's tasks were not claimed")
        svc.linkSwarms([swarm])
        XCTAssertEqual(svc.intake(a.id)?.swarmIDs, [swarm], "once")
        clock.addTimeInterval(IntakeService.calibrationTTL + 1)
        XCTAssertEqual(svc.calibration(project: "/p")?.sampleCount, 3)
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
