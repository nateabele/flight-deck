import XCTest
@testable import IntakeKit

final class EstimateScaleTests: XCTestCase {
    private func samples(_ ratio: Double, count: Int, basis: EstimateBasis = .legacy) -> [EstimateCalibration.Sample] {
        Array(repeating: .init(kind: nil, estimate: 100, actual: 100 * ratio, basis: basis), count: count)
    }

    /// Estimates written as agent time are not scaled until something measures them, and what the
    /// old wording measured says nothing about the new: a fresh plan's 17-minute task reads 17.
    func testAnAgentTimeEstimateWithNoSamplesIsUnscaled() {
        let scale = EstimateScale.blend(basis: .agentWallTime)
        XCTAssertEqual(scale.ratio, 1.0, accuracy: 1e-12)
        XCTAssertEqual(scale.sampleCount, 0)
        XCTAssertEqual(scale.scaled(17), 17, accuracy: 1e-9)
    }

    func testLegacySamplesDoNotMoveTheAgentTimeScaleAndTheOtherWayRound() {
        let legacy = samples(0.07, count: 40)
        let agent = samples(1.4, count: 40, basis: .agentWallTime)
        XCTAssertEqual(EstimateScale.blend(basis: .agentWallTime, machine: legacy, project: legacy, swarm: legacy).ratio, 1.0, accuracy: 1e-12)
        XCTAssertEqual(EstimateScale.blend(basis: .legacy, machine: agent, project: agent, swarm: agent).ratio,
                       EstimateScale.builtInRatio, accuracy: 1e-12)
        let both = EstimateScale.blend(basis: .agentWallTime, swarm: legacy + agent)
        XCTAssertEqual(both.sampleCount, 40)
        XCTAssertGreaterThan(both.ratio, 1.2)
    }

    func testTheAgentTimeScaleBlendsFromOneWithTheSameWeightsAndBand() {
        let one = EstimateScale.blend(basis: .agentWallTime, swarm: samples(2, count: 1, basis: .agentWallTime)).ratio
        XCTAssertEqual(one, pow(2, 0.25), accuracy: 1e-9, "one task of three-and-one weight: a quarter of the way in log space")
        XCTAssertEqual(EstimateScale.blend(basis: .agentWallTime, swarm: samples(0.0001, count: 500, basis: .agentWallTime)).ratio, EstimateScale.band.lowerBound)
        XCTAssertEqual(EstimateScale.blend(basis: .agentWallTime, swarm: samples(40, count: 500, basis: .agentWallTime)).ratio, EstimateScale.band.upperBound)
    }

    func testAMixedSetScalesEachTaskByItsOwnBasis() {
        let scaling = EstimateScaling(legacy: EstimateScale(ratio: 0.1, sampleCount: 4), agentWallTime: .identity,
                                      basisByTask: ["new": .agentWallTime, "old": .legacy], defaultBasis: .legacy, unscaled: ["redone"])
        XCTAssertEqual(scaling.scaled(300, task: "old"), 30, accuracy: 1e-9)
        XCTAssertEqual(scaling.scaled(30, task: "new"), 30, accuracy: 1e-9)
        XCTAssertEqual(scaling.scaled(30, task: "redone"), 30, accuracy: 1e-9)
        XCTAssertEqual(scaling.scaled(300, task: "unlisted"), 30, accuracy: 1e-9, "the default basis")
    }

    func testNoSamplesUseTheBuiltInPrior() {
        let scale = EstimateScale.blend()
        XCTAssertEqual(scale.ratio, EstimateScale.builtInRatio, accuracy: 1e-12)
        XCTAssertEqual(scale.sampleCount, 0)
        XCTAssertTrue(EstimateScale.band.contains(EstimateScale.builtInRatio))
    }

    func testOneMeasuredTaskMovesTheRatioPartWayNotAllTheWay() {
        let scale = EstimateScale.blend(swarm: samples(0.05, count: 1))
        XCTAssertLessThan(scale.ratio, EstimateScale.builtInRatio)
        XCTAssertGreaterThan(scale.ratio, 0.05)
        XCTAssertEqual(scale.sampleCount, 1)
    }

    func testTheRatioApproachesTheMeasuredOneAsSamplesGrow() {
        let few = EstimateScale.blend(swarm: samples(0.05, count: 2)).ratio
        let some = EstimateScale.blend(swarm: samples(0.05, count: 10)).ratio
        let many = EstimateScale.blend(swarm: samples(0.05, count: 200)).ratio
        XCTAssertGreaterThan(few, some)
        XCTAssertGreaterThan(some, many)
        XCTAssertEqual(many, 0.05, accuracy: 0.005)
    }

    /// Four closed Quarry tasks (the diagnosis' 0.071 median) already pull most of the way, where
    /// the old calibration waited for a fifth and then only fed the next planning round.
    func testFourTasksAreUsedWithoutWaitingForFive() {
        let scale = EstimateScale.blend(swarm: samples(0.071, count: 4))
        XCTAssertLessThan(scale.ratio, 0.11)
        XCTAssertEqual(scale.sampleCount, 4)
    }

    func testTheRunningSwarmOutweighsTheProjectAndTheProjectTheMachine() {
        let machine = samples(0.5, count: 10), project = samples(0.2, count: 10), swarm = samples(0.1, count: 10)
        let machineOnly = EstimateScale.blend(machine: machine).ratio
        let withProject = EstimateScale.blend(machine: machine, project: project).ratio
        let withSwarm = EstimateScale.blend(machine: machine, project: project, swarm: swarm).ratio
        XCTAssertGreaterThan(machineOnly, withProject)
        XCTAssertGreaterThan(withProject, withSwarm)
        XCTAssertEqual(EstimateScale.blend(machine: machine, project: project, swarm: swarm).sampleCount, 30)
    }

    func testAMachineWidePriorSeedsAProjectWithNoSamples() {
        let scale = EstimateScale.blend(machine: samples(0.4, count: 30))
        XCTAssertEqual(scale.ratio, 0.4, accuracy: 0.05)
    }

    /// Estimates that are far too long or far too short are corrected, but one outlier run cannot
    /// zero a task or inflate it past twice its estimate.
    /// The four closed Quarry tasks (estimates 190, 240, 440, 365 against 19.0, 17.0, 18.3, 34.9 minutes),
    /// all legacy: the same 0.098 the replay used, so its 637 min at cap 3 and 450 at cap 9 stand.
    func testTheQuarryLegacyRatioIsUnchanged() {
        let quarry: [EstimateCalibration.Sample] = [(190, 19.0), (240, 17.0), (440, 18.3), (365, 34.9)]
            .map { .init(kind: nil, estimate: $0.0, actual: $0.1) }
        XCTAssertEqual(EstimateScale.blend(swarm: quarry).ratio, 0.098, accuracy: 0.0005)
    }

    func testTheRatioIsClampedToTheBand() {
        XCTAssertEqual(EstimateScale.blend(swarm: samples(0.0001, count: 500)).ratio, EstimateScale.band.lowerBound)
        XCTAssertEqual(EstimateScale.blend(swarm: samples(40, count: 500)).ratio, EstimateScale.band.upperBound)
    }

    func testSamplesWithNoEstimateOrNoActualAreIgnored() {
        let bad: [EstimateCalibration.Sample] = [.init(kind: nil, estimate: 0, actual: 5), .init(kind: nil, estimate: 10, actual: .nan),
                                                 .init(kind: nil, estimate: 10, actual: -1)]
        let scale = EstimateScale.blend(swarm: bad)
        XCTAssertEqual(scale.ratio, EstimateScale.builtInRatio, accuracy: 1e-12)
        XCTAssertEqual(scale.sampleCount, 0)
    }

    func testScalingKeepsAWholeMinuteFloorOfOne() {
        let scale = EstimateScale(ratio: 0.03, sampleCount: 9)
        XCTAssertEqual(scale.scaled(100), 3, accuracy: 1e-12)
        XCTAssertEqual(scale.scaled(10), 1, accuracy: 1e-12, "a task is never shorter than a minute")
        XCTAssertEqual(EstimateScale.identity.scaled(42), 42)
    }

    func testTheBuiltInAnchorIsTheMeasuredMedian() {
        XCTAssertEqual(EstimateScale.typicalMinutes, 17)
        XCTAssertEqual(EstimateScale.usualMinutes, 8...35)
    }
}
