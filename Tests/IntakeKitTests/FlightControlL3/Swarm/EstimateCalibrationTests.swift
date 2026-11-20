import XCTest
@testable import IntakeKit

final class EstimateCalibrationTests: XCTestCase {
    private func samples(_ pairs: [(Int, Double)], kind: String? = "feature") -> [EstimateCalibration.Sample] {
        pairs.map { .init(kind: kind, estimate: $0.0, actual: $0.1) }
    }
    private let fiveSamples: [(Int, Double)] = [(10, 15), (20, 30), (30, 45), (40, 60), (50, 75)]

    func testCalibrationNeedsFiveSamples() {
        XCTAssertNil(EstimateCalibration.from(samples(Array(fiveSamples.prefix(4)))))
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
            In this project, tasks took 1.5× their estimates (median of 5 tasks).
            Median actual minutes by kind: bug: 60, feature: 30
            Adjust your estimates for this.
            """)
    }

    func testTheRatioRoundsToOneDecimalInThePrompt() throws {
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(Array(repeating: (100, 146.0), count: 5))))
        XCTAssertEqual(calibration.ratio, 1.46, accuracy: 1e-9)
        XCTAssertTrue(calibration.promptBlock.contains("1.5×"))
    }

    func testCodableRoundTrips() throws {
        let calibration = try XCTUnwrap(EstimateCalibration.from(samples(fiveSamples)))
        let decoded = try JSONDecoder().decode(EstimateCalibration.self, from: JSONEncoder().encode(calibration))
        XCTAssertEqual(decoded, calibration)
    }
}
