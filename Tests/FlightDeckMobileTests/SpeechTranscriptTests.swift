@testable import FlightDeckMobile
import XCTest

/// The text both listeners hand out: finalized segments in order, then whatever volatile text
/// is still being revised. Plain values, so it runs on any simulator, iOS 26 or not.
final class SpeechTranscriptTests: XCTestCase {
    func testVolatileTextIsReplacedNotAppended() {
        var transcript = SpeechTranscript()
        transcript.apply("open", isFinal: false)
        transcript.apply("open the", isFinal: false)
        XCTAssertEqual(transcript.text, "open the")
    }

    func testFinalizedSegmentClearsVolatileAndStays() {
        var transcript = SpeechTranscript()
        transcript.apply("open the", isFinal: false)
        transcript.apply("Open the API tab.", isFinal: true)
        XCTAssertEqual(transcript.text, "Open the API tab.")
        transcript.apply("and", isFinal: false)
        XCTAssertEqual(transcript.text, "Open the API tab. and", "trailing volatile text follows the finalized text")
    }

    func testSegmentsJoinWithOneSpace() {
        var transcript = SpeechTranscript()
        transcript.apply("Stop.", isFinal: true)
        transcript.apply(" Then go.", isFinal: true)
        transcript.apply("now", isFinal: false)
        XCTAssertEqual(transcript.text, "Stop. Then go. now", "a segment that brings its own space gets no second one")
    }

    func testEmptyVolatileLeavesFinalizedAlone() {
        var transcript = SpeechTranscript()
        transcript.apply("Yes.", isFinal: true)
        transcript.apply("", isFinal: false)
        XCTAssertEqual(transcript.text, "Yes.")
    }

    // MARK: SFSpeechRecognizer results

    /// The on-device recognizer starts over after a pause; every sentence must still be sent
    /// (reported 2026-12-09: only the last one was).
    func testRecognizerSegmentsAfterPausesAreAllKept() {
        var transcript = SpeechTranscript()
        transcript.applyRecognizerResult("Open the", endsSegment: false)
        transcript.applyRecognizerResult("Open the API tab.", endsSegment: true)
        transcript.applyRecognizerResult("Then run", endsSegment: false)
        transcript.applyRecognizerResult("Then run the tests.", endsSegment: true)
        transcript.applyRecognizerResult("And push", endsSegment: false)
        XCTAssertEqual(transcript.text, "Open the API tab. Then run the tests. And push")
    }

    /// A recognizer that carries the earlier text on in its results gets it once, not twice.
    func testRecognizerThatRepeatsEarlierTextIsNotDoubled() {
        var transcript = SpeechTranscript()
        transcript.applyRecognizerResult("Open the API tab.", endsSegment: true)
        transcript.applyRecognizerResult("Open the API tab. Then run", endsSegment: false)
        XCTAssertEqual(transcript.text, "Open the API tab. Then run")
        transcript.applyRecognizerResult("Open the API tab. Then run the tests.", endsSegment: true)
        transcript.applyRecognizerResult("Open the API tab. Then run the tests. Now", endsSegment: false)
        XCTAssertEqual(transcript.text, "Open the API tab. Then run the tests. Now")
    }

    /// A start-over with no segment end announced still keeps what came before it.
    func testUnannouncedStartOverKeepsTheEarlierWords() {
        var transcript = SpeechTranscript()
        transcript.applyRecognizerResult("open the API tab please", endsSegment: false)
        transcript.applyRecognizerResult("then", endsSegment: false)
        XCTAssertEqual(transcript.text, "open the API tab please then")
    }

    /// Revisions that shrink a partial a little, or keep its first word, stay revisions.
    func testOrdinaryRevisionsReplaceTheVolatileText() {
        var transcript = SpeechTranscript()
        transcript.applyRecognizerResult("who is waiting on", endsSegment: false)
        transcript.applyRecognizerResult("who's waiting", endsSegment: false)
        XCTAssertEqual(transcript.text, "who's waiting")
        transcript.applyRecognizerResult("Who's", endsSegment: false)
        XCTAssertEqual(transcript.text, "Who's")
    }

    /// A replaced task's unfinished words are kept, and the new task's results start fresh.
    func testRestartKeepsVolatileWords() {
        var transcript = SpeechTranscript()
        transcript.applyRecognizerResult("Stop the swarm", endsSegment: false)
        transcript.recognizerRestarted()
        transcript.applyRecognizerResult("now", endsSegment: false)
        XCTAssertEqual(transcript.text, "Stop the swarm now")
    }
}
