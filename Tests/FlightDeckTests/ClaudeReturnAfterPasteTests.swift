import XCTest
@testable import FlightDeck

/// **claude's Return waits until claude has visibly read the paste in front of it.**
///
/// The failure, from a `flightdeck send` to a freshly opened tab on 2026-11-08 (session
/// `94CCDAC4`): the message was typed into the box and the Return after it arrived as part of
/// the paste, so no turn started and `send --wait` timed out. Replayed byte for byte against a
/// real claude 2.1.319 in a pty: a paste and its Return that claude reads in ONE chunk left the
/// text unsent in 8 of 10 runs, and the same bytes with the Return written after claude had
/// read the paste submitted in 5 of 5. ghostty writes both from one main-thread tick, so they
/// reach claude as one chunk whenever claude is slow to read — which a tab ten seconds into its
/// own startup is.
///
/// A fixed delay before Return (codex's fix) only opens a gap on the WIRE; a claude still busy
/// past that delay reads both writes in one chunk all the same. What proves claude has read the
/// paste is the paste on screen, since claude draws it only after reading it. So `submit` holds
/// Return until the composer shows the pasted text, and these tests drive that by holding each
/// settle continuation and choosing when the paste appears.
///
/// `SpyInjector.sendText` records the paste without drawing it — exactly a claude that has not
/// read it yet — and `typeDraft` is how each test makes claude "catch up".
@MainActor
final class ClaudeReturnAfterPasteTests: XCTestCase {
    private let message = "You are the 'cloudq owner' tab. Run `/usr/bin/python3 /x/cloudq --capture` and reply."

    /// Holds every settle continuation, so the test decides when each hop runs.
    private final class Hops {
        var pending: [() -> Void] = []
        func settle(_ work: @escaping () -> Void) { pending.append(work) }
        /// Fails rather than traps on an empty list, so a drive that finished early reads as
        /// a failed assertion and the rest of the class still runs.
        func runNext(file: StaticString = #filePath, line: UInt = #line) {
            guard !pending.isEmpty else {
                return XCTFail("no hop is pending: the drive already finished", file: file, line: line)
            }
            pending.removeFirst()()
        }
    }

    /// **The regression.** Claude has not drawn the paste yet, so Return must not go out; once
    /// the composer shows it, Return goes out on the next hop and the drive finishes `true`.
    /// Against the old `submit`, Return went out in the same hop as the paste, so the first
    /// assertion after the kill hop fails.
    func testReturnWaitsUntilTheComposerShowsThePaste() {
        let spy = SpyInjector()
        let hops = Hops()
        var outcomes: [Bool] = []

        XCTAssertTrue(ClaudeTextChannel().submit(
            message, into: spy, settle: hops.settle,
            stillWanted: { true }, onFinished: { outcomes.append($0) }
        ))

        hops.runNext()   // the kill's settle: the paste is written
        XCTAssertEqual(spy.events, [.killLine, .text(message)],
                       "no Return in the same burst as the paste it would be folded into")
        XCTAssertEqual(hops.pending.count, 1, "the Return waits on a hop of its own")

        hops.runNext()   // claude has still not drawn the paste
        XCTAssertEqual(spy.events, [.killLine, .text(message)],
                       "a paste claude has not drawn is a paste it may not have read")
        XCTAssertEqual(outcomes, [])

        spy.typeDraft([message])   // claude reads the paste and draws it
        hops.runNext()
        XCTAssertEqual(spy.events, [.killLine, .text(message), .ret])
        XCTAssertEqual(outcomes, [true])
        XCTAssertTrue(hops.pending.isEmpty, "no hop left over once the drive has finished")
    }

    /// A long message wraps across several rows of the box. The check reads the rows as one
    /// string with whitespace removed, so the wrap points cannot hide the paste.
    func testAWrappedPasteCounts() {
        let spy = SpyInjector()
        let hops = Hops()
        var outcomes: [Bool] = []
        XCTAssertTrue(ClaudeTextChannel().submit(
            message, into: spy, settle: hops.settle,
            stillWanted: { true }, onFinished: { outcomes.append($0) }
        ))
        hops.runNext()
        spy.typeDraft(["You are the 'cloudq owner' tab. Run `/usr/bin/python3 /x/clo",
                       "udq --capture` and reply."])
        hops.runNext()
        XCTAssertEqual(spy.events.last, .ret)
        XCTAssertEqual(outcomes, [true])
    }

    /// claude folds a large paste into a `[Pasted text #1 +N lines]` chip, so the text itself
    /// never shows. The chip is just as good a proof that the paste was read.
    func testClaudesPastedTextChipCounts() {
        let spy = SpyInjector()
        let hops = Hops()
        XCTAssertTrue(ClaudeTextChannel().submit(
            message, into: spy, settle: hops.settle,
            stillWanted: { true }, onFinished: { _ in }
        ))
        hops.runNext()
        spy.typeDraft(["[Pasted text #1 +12 lines]"])
        hops.runNext()
        XCTAssertEqual(spy.events.last, .ret)
    }

    /// **The wait is bounded, and running out of it still submits.** A screen this build
    /// cannot read must not leave the text typed and unsent forever: that is the original bug.
    /// After the bound, Return goes out anyway, which is what every submit did before this fix.
    func testAPasteThatNeverShowsIsStillSubmittedAfterTheBound() {
        let spy = SpyInjector()
        let hops = Hops()
        var outcomes: [Bool] = []
        XCTAssertTrue(ClaudeTextChannel().submit(
            message, into: spy, settle: hops.settle,
            stillWanted: { true }, onFinished: { outcomes.append($0) }
        ))
        var ran = 0
        while !hops.pending.isEmpty, ran < 100 {
            hops.runNext()
            ran += 1
        }
        XCTAssertEqual(spy.events, [.killLine, .text(message), .ret])
        XCTAssertEqual(outcomes, [true], "exactly once")
        XCTAssertEqual(ran, 1 + ClaudeTextChannel.pasteWaitHops,
                       "the kill's hop, then the bounded wait, and no more")
    }

    /// The draft a kill took is yanked back AFTER the Return, never before it: a yank landing
    /// before the Return would put the draft into the submitted turn.
    func testAKilledDraftIsYankedBackAfterTheReturn() {
        let spy = SpyInjector()
        spy.typeDraft(["half-written thought"])
        let hops = Hops()
        XCTAssertTrue(ClaudeTextChannel().submit(
            message, into: spy, settle: hops.settle,
            stillWanted: { true }, onFinished: { _ in }
        ))
        hops.runNext()
        XCTAssertFalse(spy.events.contains(.yank), "the draft waits for the Return too")
        spy.typeDraft([message])
        hops.runNext()
        XCTAssertEqual(spy.events, [.killLine, .text(message), .ret, .yank])
    }
}
