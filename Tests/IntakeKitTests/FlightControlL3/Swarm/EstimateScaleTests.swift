import XCTest
@testable import IntakeKit

final class EstimateScaleTests: XCTestCase {
    private func samples(_ ratio: Double, count: Int) -> [EstimateCalibration.Sample] {
        Array(repeating: .init(kind: nil, estimate: 100, actual: 100 * ratio), count: count)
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
