@testable import FlightDeckMobile
import XCTest

/// The text `AnalyzerListener` hands out: finalized segments in order, then whatever volatile
/// text is still being revised. Plain values, so it runs on any simulator, iOS 26 or not.
final class AnalyzerTranscriptTests: XCTestCase {
    func testVolatileTextIsReplacedNotAppended() {
        var transcript = AnalyzerTranscript()
        transcript.apply("open", isFinal: false)
        transcript.apply("open the", isFinal: false)
        XCTAssertEqual(transcript.text, "open the")
    }

    func testFinalizedSegmentClearsVolatileAndStays() {
        var transcript = AnalyzerTranscript()
        transcript.apply("open the", isFinal: false)
        transcript.apply("Open the API tab.", isFinal: true)
        XCTAssertEqual(transcript.text, "Open the API tab.")
        transcript.apply("and", isFinal: false)
        XCTAssertEqual(transcript.text, "Open the API tab. and", "trailing volatile text follows the finalized text")
    }

    func testSegmentsJoinWithOneSpace() {
        var transcript = AnalyzerTranscript()
        transcript.apply("Stop.", isFinal: true)
        transcript.apply(" Then go.", isFinal: true)
        transcript.apply("now", isFinal: false)
        XCTAssertEqual(transcript.text, "Stop. Then go. now", "a segment that brings its own space gets no second one")
    }

    func testEmptyVolatileLeavesFinalizedAlone() {
        var transcript = AnalyzerTranscript()
        transcript.apply("Yes.", isFinal: true)
        transcript.apply("", isFinal: false)
        XCTAssertEqual(transcript.text, "Yes.")
    }
}
