import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The one-speaker queue (spec §4.2 rules, §6.1). Driven with a fake `Speaker` whose lines end
/// only when the test says so.
@MainActor
final class SpeechQueueTests: XCTestCase {
    private var speaker: FakeSpeaker!
    private var settings: VoiceSettings!
    private var queue: SpeechQueue!

    override func setUp() async throws {
        try await super.setUp()
        speaker = FakeSpeaker()
        settings = isolatedVoiceSettings()
        queue = SpeechQueue(speaker: speaker, settings: settings)
    }

    func testHigherTierPlaysNextButDoesNotCut() {
        queue.enqueue("Seed finished.", tier: 4, earcon: .done)
        queue.enqueue("Auth finished.", tier: 4, earcon: .done)
        queue.enqueue("Docs needs you.", tier: 1, earcon: .needsYou)

        XCTAssertEqual(speaker.spoken, ["Seed finished."], "a tier-1 line never cuts the line playing")
        XCTAssertEqual(speaker.stops, 0)
        XCTAssertTrue(queue.isSpeaking)

        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken.last, "Docs needs you.", "it plays next, ahead of the waiting tier 4")
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken.last, "Auth finished.")
        speaker.finishCurrent()
        XCTAssertFalse(queue.isSpeaking)
    }

    func testSameTierIsFirstInFirstOut() {
        queue.enqueue("One.", tier: 2, earcon: nil)
        queue.enqueue("Two.", tier: 2, earcon: nil)
        queue.enqueue("Three.", tier: 2, earcon: nil)
        speaker.finishCurrent()
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken, ["One.", "Two.", "Three."])
    }

    func testCutStopsAndClears() {
        queue.enqueue("Seed finished.", tier: 4, earcon: nil)
        queue.enqueue("Auth finished.", tier: 4, earcon: nil)

        queue.cut()

        XCTAssertEqual(speaker.stops, 1)
        XCTAssertFalse(queue.isSpeaking)
        XCTAssertEqual(speaker.spoken, ["Seed finished."], "the cut line's done callback must not start the next")
        speaker.finishCurrent()
        XCTAssertEqual(speaker.spoken, ["Seed finished."], "the queue is empty after a cut")
    }

    func testSayAgainReplaysLast() {
        queue.enqueue("Seed finished.", tier: 4, earcon: .done)
        speaker.finishCurrent()
        queue.enqueue("Auth needs you.", tier: 1, earcon: .needsYou)
        queue.cut()

        queue.sayAgain()

        XCTAssertEqual(speaker.spoken, ["Seed finished.", "Auth needs you.", "Auth needs you."],
                       "the line a press cut is the one 'say again' means")
        XCTAssertEqual(speaker.earcons, [.done, .needsYou], "a replay has no earcon")
        speaker.finishCurrent()
        queue.sayAgain()
        XCTAssertEqual(speaker.spoken.last, "Auth needs you.", "a replay does not push itself into the history")
    }

    func testSayAgainKeepsTenLines() {
        for n in 0..<12 {
            queue.enqueue("Line \(n).", tier: 4, earcon: nil)
            speaker.finishCurrent()
        }
        XCTAssertEqual(queue.history, (2..<12).map { "Line \($0)." })
    }

    func testEarconPrecedesLineAndHonoursSetting() {
        queue.enqueue("Seed needs you.", tier: 1, earcon: .needsYou)
        XCTAssertEqual(speaker.earcons, [.needsYou])
        speaker.finishCurrent()

        settings.earcons = false
        queue.enqueue("Auth needs you.", tier: 1, earcon: .needsYou)
        XCTAssertEqual(speaker.earcons, [.needsYou], "earcons off plays the line alone")
        XCTAssertEqual(speaker.spoken.last, "Auth needs you.")
    }

    func testIdleAfterPromptingFiresOnlyWhenQueueDrains() {
        var fired = 0
        queue.onIdleAfterPrompting = { fired += 1 }

        queue.enqueue("Seed wants to run Bash. Allow?", tier: 1, earcon: nil, opensFollowUp: true)
        queue.enqueue("Auth finished.", tier: 4, earcon: nil)
        speaker.finishCurrent()
        XCTAssertEqual(fired, 0, "another line is waiting; the window would open over it")
        speaker.finishCurrent()
        XCTAssertEqual(fired, 0, "the last line did not prompt")

        queue.enqueue("Seed wants to run Bash. Allow?", tier: 1, earcon: nil, opensFollowUp: true)
        speaker.finishCurrent()
        XCTAssertEqual(fired, 1)

        queue.enqueue("Seed wants to run Bash. Allow?", tier: 1, earcon: nil, opensFollowUp: true)
        queue.cut()
        XCTAssertEqual(fired, 1, "a cut line did not finish")
    }

    func testReportsTheLineBeingSpoken() {
        var lines: [String?] = []
        queue.onSpeakingChanged = { lines.append($0) }
        queue.enqueue("One.", tier: 4, earcon: nil)
        queue.enqueue("Two.", tier: 4, earcon: nil)
        speaker.finishCurrent()
        speaker.finishCurrent()
        XCTAssertEqual(lines, ["One.", "Two.", nil])
    }
}
