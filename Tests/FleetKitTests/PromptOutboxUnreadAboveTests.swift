import XCTest
@testable import FleetKit

/// `PromptOutbox.turnMayBeAbove(_:)`: the turn that retires an entry can land in a stretch of
/// the transcript the phone never read, above the oldest page it holds, and the outbox has to
/// say so — `reconcile` only ever sees what the feed holds.
///
/// **The 2026-11-14 report.** The phone sent the first message to a tab it had just opened, so
/// there was no transcript to read: claude writes the file only when it takes its first turn.
/// The phone was suspended before the turn landed, and its first successful read was a
/// `.latest` page — the newest 40 records, every one of them written after the turn. The turn
/// sat on line 11, above everything the phone held, and nothing ever read it: forward polls
/// only read what comes after. The entry stayed `.delivered` for an hour and the detector
/// reported a message the agent had answered as `neverApplied`.
final class PromptOutboxUnreadAboveTests: XCTestCase {
    private let sent = Date(timeIntervalSince1970: 1_800_000_000)

    /// Claude's own spelling: fractional seconds, `Z`.
    private func stamp(_ offset: TimeInterval) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: sent.addingTimeInterval(offset))
    }

    private func record(_ id: String, _ text: String, at offset: TimeInterval?) -> TimelineItem {
        TimelineItem(id: id, kind: .assistantText, status: .complete, body: .init(text: text),
                     at: offset.map(stamp))
    }

    private func turn(_ id: String, _ text: String, at offset: TimeInterval) -> TimelineItem {
        TimelineItem(id: id, kind: .userTurn, status: .complete, body: .init(text: text),
                     at: stamp(offset))
    }

    /// A feed holding one page, as `.latest` hands it over: `hasMore` is whether anything
    /// precedes `start`.
    private func feed(_ items: [TimelineItem], start: Int, end: Int, hasOlder: Bool) -> TimelineFeed {
        var feed = TimelineFeed()
        feed.merge(TimelinePage(session: UUID(), items: items, start: start, end: end,
                                hasMore: hasOlder, reset: false))
        return feed
    }

    /// The newest records of a turn that started after the send, with history above them.
    private func latestPageAfterTheSend() -> TimelineFeed {
        feed([record("8000#0", "Found it: daemon 1157 is spinning.", at: 95),
              record("8600#0", "It never reads while it writes.", at: 97)],
             start: 8000, end: 9100, hasOlder: true)
    }

    func testAnEntryFiledBeforeTheTranscriptExistedLooksAboveAPageThatStartsAfterIt() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "Why is fd-abduco pegging my CPU?", filedOn: TimelineFeed(), at: sent)
        outbox.deliver(token)
        let feed = latestPageAfterTheSend()

        outbox.reconcile(with: feed.items)

        XCTAssertEqual(outbox.entries.map(\.id), [token], "nothing the feed holds confirms it")
        XCTAssertTrue(outbox.turnMayBeAbove(feed),
                      "every record held was written after the send, so the turn can only be above")
    }

    /// The read upwards has to end somewhere, and this is where: a record written before the
    /// message was sent. The turn cannot be older than the message.
    func testOnceTheFeedReachesBackPastTheSendThereIsNothingAboveToRead() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: TimelineFeed(), at: sent)
        outbox.deliver(token)
        let feed = feed([record("100#0", "Earlier work.", at: -3600),
                         record("8000#0", "Later work.", at: 95)],
                        start: 100, end: 9100, hasOlder: true)

        XCTAssertFalse(outbox.turnMayBeAbove(feed))
    }

    /// The phone's clock is not the Mac's. A record stamped a minute before the send, by the
    /// Mac, is not proof the turn is not above it.
    func testARecordStampedJustBeforeTheSendIsNotProof() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: TimelineFeed(), at: sent)
        outbox.deliver(token)
        let feed = feed([record("5000#0", "Close to the send.", at: -60)],
                        start: 5000, end: 9100, hasOlder: true)

        XCTAssertTrue(outbox.turnMayBeAbove(feed))
    }

    func testOnceTheFeedReachesTheTopThereIsNothingAboveToRead() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: TimelineFeed(), at: sent)
        outbox.deliver(token)
        let feed = feed([record("0#0", "The very first record.", at: 95)],
                        start: 0, end: 9100, hasOlder: false)

        XCTAssertFalse(outbox.turnMayBeAbove(feed))
    }

    /// A page of records that carry no timestamp proves nothing about where the send falls,
    /// so the answer is to keep reading; reaching the top still ends it.
    func testUndatedRecordsDoNotEndTheReadUpwards() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: TimelineFeed(), at: sent)
        outbox.deliver(token)
        let feed = feed([record("8000#0", "No timestamp.", at: nil)],
                        start: 8000, end: 9100, hasOlder: true)

        XCTAssertTrue(outbox.turnMayBeAbove(feed))
    }

    /// **The case that must cost nothing, because it is every ordinary send.** Filed on a feed
    /// that had read the transcript, the turn is appended after what the feed held, and forward
    /// reads cover that. A busy agent fills a page in seconds, so recent records with older
    /// history above them are the common state, and reading upwards for them would fetch
    /// history on every message.
    func testAnEntryFiledOnAFeedThatHadReadTheTranscriptNeverLooksAbove() {
        let feed = latestPageAfterTheSend()
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: feed, at: sent)
        outbox.deliver(token)

        XCTAssertFalse(outbox.turnMayBeAbove(feed))
    }

    /// The same for the older spelling, which says nothing about whether the feed had read
    /// anything: it is the one every existing caller uses, and none of them is blind.
    func testTheItemsOnlyFilingIsNeverBlind() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", alreadyShowing: [])
        outbox.deliver(token)

        XCTAssertFalse(outbox.turnMayBeAbove(latestPageAfterTheSend()))
    }

    func testARetiredEntryAsksForNothing() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: TimelineFeed(), at: sent)
        outbox.deliver(token)
        let feed = feed([turn("8000#0", "ship it", at: 2), record("8600#0", "On it.", at: 3)],
                        start: 8000, end: 9100, hasOlder: true)

        outbox.reconcile(with: feed.items)

        XCTAssertTrue(outbox.entries.isEmpty)
        XCTAssertFalse(outbox.turnMayBeAbove(feed))
    }

    /// The Mac said no, or the message never left: no turn is coming, so there is nothing to
    /// read upwards for. A send that went unanswered (`transport`) may still have been typed,
    /// which is why `reconcile` ignores state, and that one still looks.
    func testOnlyAnEntryThatMayHaveBeenTypedLooksAbove() {
        let feed = latestPageAfterTheSend()
        for (origin, looks) in [(PromptOutboxEntry.FailureOrigin.mac, false),
                                (.offline, false), (.transport, true)] {
            var outbox = PromptOutbox()
            let token = UUID()
            outbox.add(id: token, text: "ship it", filedOn: TimelineFeed(), at: sent)
            outbox.fail(token, "no", origin: origin)

            XCTAssertEqual(outbox.turnMayBeAbove(feed), looks, "\(origin)")
        }
    }

    func testADismissedEntryAsksForNothing() {
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: TimelineFeed(), at: sent)
        outbox.fail(token, "no", origin: .transport)

        outbox.dismiss(token)

        XCTAssertFalse(outbox.turnMayBeAbove(latestPageAfterTheSend()))
    }

    /// A feed thrown away — a `reset`, a replaced file, a restored copy too far behind — starts
    /// again from `.latest`, which jumps exactly the way a first read does. An entry filed on
    /// the old feed has lost its place and must look above the new one.
    func testAnEntryWhoseFeedWasDiscardedLooksAboveTheNextOne() {
        let loaded = feed([record("100#0", "Before the send.", at: -30)],
                          start: 100, end: 200, hasOlder: false)
        var outbox = PromptOutbox()
        let token = UUID()
        outbox.add(id: token, text: "ship it", filedOn: loaded, at: sent)
        outbox.deliver(token)

        outbox.feedDiscarded()

        XCTAssertTrue(outbox.turnMayBeAbove(latestPageAfterTheSend()))
    }
}
