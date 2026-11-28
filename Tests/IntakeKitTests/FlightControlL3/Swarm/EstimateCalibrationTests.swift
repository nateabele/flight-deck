import XCTest
@testable import IntakeKit

final class EstimateCalibrationTests: XCTestCase {
    private func samples(_ pairs: [(Int, Double)], kind: String? = "feature") -> [EstimateCalibration.Sample] {
        pairs.map { .init(kind: kind, estimate: $0.0, actual: $0.1) }
    }
    private let fiveSamples: [(Int, Double)] = [(10, 15), (20, 30), (30, 45), (40, 60), (50, 75)]

    /// Fewer than five used to give nothing, so a project with four finished tasks (Quarry) was
    /// uncalibrated; the blend weighs a short sample instead.
    func testAFewSamplesAreEnoughButNoneAreNot() throws {
        XCTAssertNil(EstimateCalibration.from([]))
        XCTAssertNil(EstimateCalibration.from(samples([(0, 5)])))
        let four = try XCTUnwrap(EstimateCalibration.from(samples(Array(fiveSamples.prefix(4)))))
        XCTAssertEqual(four.sampleCount, 4)
    }

    func testTheMedianMinutesOfAllTheTasksAreKept() throws {
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(fiveSamples, kind: nil)))
        XCTAssertEqual(calibration.medianMinutes, 45)
    }

    func testAnOldFileWithoutMedianMinutesStillDecodes() throws {
        let old = #"{"sampleCount":5,"ratio":1.5,"medianByKind":{}}"#
        let decoded = try JSONDecoder().decode(EstimateCalibration.self, from: Data(old.utf8))
        XCTAssertNil(decoded.medianMinutes)
    }

    func testCalibrationRatioAndKindMedians() throws {
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(fiveSamples)))
        XCTAssertEqual(calibration.sampleCount, 5)
        XCTAssertEqual(calibration.ratio, 1.5)
        XCTAssertEqual(calibration.medianByKind["feature"], 45)
    }

    func testEvenCountsUseTheLowerMedian() throws {
        let pairs: [(Int, Double)] = [(10, 10), (10, 20), (10, 30), (10, 40), (10, 50), (10, 60)]
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(pairs)))
        XCTAssertEqual(calibration.ratio, 3)
        XCTAssertEqual(calibration.medianByKind["feature"], 30)
    }

    func testSamplesWithoutAKindAreLeftOutOfTheKindMedians() throws {
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(fiveSamples, kind: nil)))
        XCTAssertEqual(calibration.medianByKind, [:])
        XCTAssertFalse(calibration.promptBlock.contains("Median actual minutes by kind"))
    }

    func testThePromptBlockNamesTheRatio() throws {
        let mixed = samples(fiveSamples.prefix(3).map { $0 }, kind: "feature") + samples([(40, 60), (50, 80)], kind: "bug")
        let calibration = try XCTUnwrap(EstimateCalibration.from(mixed))
        XCTAssertEqual(calibration.promptBlock, """
            ## Estimate calibration
            In this project, tasks took 1.50× their estimates (median of 5 tasks).
            Median actual minutes by kind: bug: 60, feature: 30
            Adjust your estimates for this.
            """)
    }

    /// One decimal read a real 0.071 as "0.1" and 0.041 as "0.0", losing the number where it matters most.
    func testTheRatioPrintsWithTwoDecimalsInThePrompt() throws {
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(Array(repeating: (100, 7.1), count: 5))))
        XCTAssertTrue(calibration.promptBlock.contains("0.07×"), calibration.promptBlock)
        let long = try XCTUnwrap(EstimateCalibration.from(samples(Array(repeating: (100, 146.0), count: 5))))
        XCTAssertTrue(long.promptBlock.contains("1.46×"))
    }

    func testAMachineWideCalibrationSaysSo() throws {
        var calibration = try XCTUnwrap(EstimateCalibration.from(samples(fiveSamples)))
        XCTAssertTrue(calibration.promptBlock.contains("In this project, tasks took"))
        calibration.machineWide = true
        XCTAssertTrue(calibration.promptBlock.contains("On this machine, tasks took"), calibration.promptBlock)
        XCTAssertTrue(Triage.estimateAnchor(calibration: calibration).hasPrefix("on this machine, finished tasks took a median of 45"))
    }

    func testCodableRoundTrips() throws {
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(fiveSamples)))
        let decoded = try JSONDecoder().decode(EstimateCalibration.self, from: JSONEncoder().encode(calibration))
        XCTAssertEqual(decoded, calibration)
    }
}
