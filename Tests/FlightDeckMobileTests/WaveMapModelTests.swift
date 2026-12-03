import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The wave map's released view: the strip's chips and header line, which wave it opens on, a
/// page's rows by urgency with the finished ones folded, a row's reason, and the open card's
/// facts and dependency lists.
@MainActor
final class WaveMapModelTests: XCTestCase {
    private typealias R = WaveMapReleasedFixture
    private typealias F = WaveMapFixture

    private func map(_ review: WireReleaseReview = R.review) throws -> ReviewWaveMap { try XCTUnwrap(ReviewWaveMap(review)) }

    private func strip(_ review: WireReleaseReview = R.review) throws -> WaveMapStrip {
        WaveMapStrip(map: try map(review), index: review.state == "review" ? nil : ReleasedTaskIndex(review),
                     currentWave: review.projectETA?.currentWave)
    }

    // MARK: strip

    func testEachWaveGetsAChipCountedByState() throws {
        let strip = try strip()
        XCTAssertEqual(strip.chips.count, 19)
        let first = strip.chips[0]
        XCTAssertEqual(first.total, 5, "three done, the blocked one and the gate")
        XCTAssertEqual(first.counts, [.done: 3, .blocked: 1, .gate: 1])
        XCTAssertEqual(first.segments(), [.done, .done, .done, .blocked, .gate])
        XCTAssertEqual(strip.chips[1].counts, [.waiting: 4])
        XCTAssertEqual(first.label(selected: true), "Wave 1")
        XCTAssertEqual(first.label(selected: false), "1")
        XCTAssertEqual(strip.chips[18].label(selected: false), "19")
    }

    func testAChipsDotsShareOutAWaveTooBigForTheRow() {
        let big = WaveMapStrip.Chip(page: 0, wave: 4, total: 43, counts: [.done: 12, .running: 1, .waiting: 30], isCurrent: false)
        let segments = big.segments(cap: 10)
        XCTAssertEqual(segments.count, 10)
        XCTAssertEqual(segments.filter { $0 == .running }.count, 1, "a state present never drops out")
        XCTAssertEqual(segments.first, .done, "finished first")
        XCTAssertEqual(segments.last, .waiting)
        XCTAssertTrue(segments.filter { $0 == .waiting }.count > segments.filter { $0 == .done }.count)
    }

    func testAChipReadsAloudWithItsCounts() throws {
        let strip = try strip()
        XCTAssertEqual(strip.chips[0].accessibilityLabel, "Wave 1, current, 3 of 5 done, 1 blocked, 1 gate")
        XCTAssertEqual(strip.chips[3].accessibilityLabel, "Wave 4, 0 of 4 done")
        let review = try self.strip(R.inReview)
        XCTAssertEqual(review.chips[1].accessibilityLabel, "Wave 2, 4 tasks")
        XCTAssertTrue(review.chips[1].counts.isEmpty, "no states before release")
        XCTAssertTrue(review.chips[1].segments().isEmpty)
    }

    func testTheHeaderIsOneLineOfCountsAndTheSpan() throws {
        let strip = try strip()
        XCTAssertEqual(strip.line(page: 0), "Wave 1 of 19 · 3 done · 1 blocked · 1 gate · ~20m")
        XCTAssertEqual(strip.line(page: 1), "Wave 2 of 19 · 4 waiting · ~45m")
        XCTAssertEqual(strip.line(page: 99), "")
        var running = R.review
        running.tasks[3].blocker = nil
        XCTAssertEqual(try self.strip(running).line(page: 0), "Wave 1 of 19 · 3 done · 1 running · 1 gate · ~20m")
        var spanless = R.review
        spanless.waveSpans = nil
        XCTAssertEqual(try self.strip(spanless).line(page: 1), "Wave 2 of 19 · 4 waiting")
    }

    func testAPlanInReviewKeepsItsTitleAndOpensOnWaveOne() throws {
        let review = R.inReview
        let strip = try strip(review)
        XCTAssertEqual(strip.line(page: 1), try map(review).title(page: 1))
        XCTAssertEqual(strip.initialPage, 0)
        var current = review
        current.projectETA?.currentWave = 5
        XCTAssertEqual(try self.strip(current).initialPage, 0, "review opens on wave 1 whatever the swarm says")
    }

    // MARK: opening wave

    func testAReleasedPlanOpensOnTheSwarmsWave() throws {
        var review = R.review
        XCTAssertEqual(try strip(review).initialPage, 0)
        review.projectETA?.currentWave = 5
        XCTAssertEqual(try strip(review).initialPage, 4)
        XCTAssertTrue(try strip(review).chips[4].isCurrent)
    }

    func testWithoutTheSwarmsWaveItOpensOnTheFirstWaveWithWorkLeft() throws {
        var review = R.review
        review.projectETA = nil
        review.tasks = review.tasks.map { var t = $0; if let wave = t.wave, wave <= 2 { t.status = "done"; t.blocker = nil }; return t }
        review.contextTasks = review.contextTasks?.map { var c = $0; c.status = "done"; return c }
        XCTAssertEqual(try strip(review).initialPage, 3, "waves 1 to 3 are finished")
        review.tasks = review.tasks.map { var t = $0; t.status = "done"; return t }
        XCTAssertEqual(try strip(review).initialPage, 0, "all done: the first")
    }

    func testASwarmWaveSqueezedOutOpensOnTheNextOne() throws {
        var review = R.review
        review.tasks.removeAll { $0.wave == 2 }
        review.projectETA?.currentWave = 3
        let strip = try strip(review)
        XCTAssertEqual(strip.chips.map(\.wave).prefix(3), [1, 2, 4])
        XCTAssertEqual(strip.initialPage, 2, "wave 3 has no tasks; wave 4 is next")
    }

    // MARK: rows

    private func ids(_ rows: [WaveMapRow]) -> [String] { rows.map(\.id) }

    func testRowsRunMostUrgentFirstWithFinishedOnesFolded() throws {
        let map = try map()
        let index = ReleasedTaskIndex(R.review)
        let rows = WaveMapRows.rows(map, page: 0, index: index, expandDone: false, open: nil)
        XCTAssertEqual(ids(rows), [R.running, R.gate, "done-0"], "blocked, then the gate, then the folded three")
        guard case .done(_, let items, let expanded) = rows[2] else { return XCTFail("a folded row") }
        XCTAssertEqual(items.map(\.id), R.finished)
        XCTAssertFalse(expanded)
        XCTAssertEqual(WaveMapRows.doneTitle(items), "3 done")
        XCTAssertEqual(WaveMapRows.doneMeta(items), "Audit the settings schema, Add the migration table, Wire the loader to the schema")
    }

    func testTheFoldOpensOnATapOrWhenAFoldedTaskIsTheOpenOne() throws {
        let map = try map()
        let index = ReleasedTaskIndex(R.review)
        let tapped = WaveMapRows.rows(map, page: 0, index: index, expandDone: true, open: nil)
        XCTAssertEqual(ids(tapped), [R.running, R.gate, "done-0"] + R.finished)
        let hopped = WaveMapRows.rows(map, page: 0, index: index, expandDone: false, open: R.finished[1])
        XCTAssertEqual(ids(hopped), ids(tapped), "a task opened by a hop is not hidden in the fold")
        XCTAssertEqual(ids(WaveMapRows.rows(map, page: 0, index: index, expandDone: false, open: R.running)).count, 3)
    }

    func testRowsKeepTheMacsOrderWithinAState() throws {
        var review = R.review
        let ext = WireContextTask(id: "fd-ext", title: "Outside", shownID: "fd-ext", wave: 0, status: "inProgress")
        func task(_ n: Int, _ status: String, dependsOn: [String] = [], blocker: WireTaskBlocker? = nil) -> WireReviewTask {
            WireReviewTask(op: n, id: "lib-t\(n)", title: "Task \(n)", origin: "new", shownID: "lib-t\(n)", wave: 1,
                           dependsOnIDs: dependsOn, neededByIDs: [], status: status, blocker: blocker)
        }
        review.tasks = [task(1, "blocked", dependsOn: ["fd-ext"]), task(2, "ready"), task(3, "inProgress"), task(4, "ready"),
                        task(5, "inProgress", blocker: R.blocker), task(6, "done"), task(7, "deferred")]
        review.contextTasks = [ext]
        let rows = WaveMapRows.rows(try map(review), page: 1, index: ReleasedTaskIndex(review), expandDone: false, open: nil)
        XCTAssertEqual(ids(rows), ["lib-t5", "lib-t7", "lib-t3", "lib-t2", "lib-t4", "lib-t1", "done-1"],
                       "blocked, gate, running, ready (2 then 4), waiting, then done")
    }

    func testAPlanInReviewKeepsItsOrderAndFoldsNothing() throws {
        let map = try map(F.review)
        let rows = WaveMapRows.rows(map, page: 1, index: nil, expandDone: false, open: nil)
        XCTAssertEqual(ids(rows), [F.surface, F.store, F.menu, F.reset])
        XCTAssertTrue(WaveMapRows.rows(map, page: 9, index: nil, expandDone: false, open: nil).isEmpty)
    }

    // MARK: a row's reason

    private func detail(_ id: String, _ review: WireReleaseReview = R.review, now: Date = R.etaNow) throws -> WaveMapDetail? {
        let map = try map(review)
        let index = ReleasedTaskIndex(review)
        return WaveMapWords.detail(try XCTUnwrap(map.item(id)), state: index.state(id), index: index, receivedAt: R.etaNow, now: now)
    }

    func testEachStateSaysWhy() throws {
        XCTAssertEqual(try detail(R.running), WaveMapDetail(text: "QuietChapel asked you", tone: .red))
        XCTAssertEqual(try detail(R.gate), WaveMapDetail(text: "Gate · outside the swarm · holds 61", tone: .orange))
        XCTAssertEqual(try detail(R.finished[0]), WaveMapDetail(text: "Done · 31m", tone: .secondary), "a done task never says who held it")
        XCTAssertEqual(try detail("lib-105"), WaveMapDetail(text: "Waiting on 1", tone: .secondary))
    }

    func testARunningTaskCountsItsMinutesOnAndTurnsOrangeOverItsEstimate() throws {
        var review = R.review
        review.tasks[3].blocker = nil
        XCTAssertEqual(try detail(R.running, review), WaveMapDetail(text: "Running · QuietChapel · 22m of ~40m", tone: .secondary))
        XCTAssertEqual(try detail(R.running, review, now: R.etaNow.addingTimeInterval(5 * 60))?.text, "Running · QuietChapel · 27m of ~40m")
        XCTAssertEqual(try detail(R.running, review, now: R.etaNow.addingTimeInterval(20 * 60)),
                       WaveMapDetail(text: "Running · QuietChapel · 42m of ~40m", tone: .orange))
        review.tasks[3].estimateMinutes = nil
        XCTAssertEqual(try detail(R.running, review)?.text, "Running · QuietChapel · 22m")
    }

    func testInReviewOnlyDriftAnExistingTaskAndTheEstimateGetAWord() throws {
        let review = F.reviewWithETA
        let map = try map(review)
        func words(_ id: String) -> WaveMapDetail? {
            WaveMapWords.detail(map.item(id)!, state: nil, index: nil, receivedAt: F.etaNow, now: F.etaNow)
        }
        XCTAssertEqual(words(F.surface), WaveMapDetail(text: "Drifted · ~20m", tone: .orange))
        XCTAssertEqual(words(F.settings), WaveMapDetail(text: "Existing task", tone: .secondary))
        XCTAssertEqual(words(F.store), WaveMapDetail(text: "~40m", tone: .secondary))
        XCTAssertNil(WaveMapWords.detail(try self.map(F.review).item(F.store)!, state: nil, index: nil, receivedAt: F.etaNow, now: F.etaNow))
    }

    func testARowReadsAsItsTitleThenItsReason() throws {
        let item = try XCTUnwrap(try map().item(R.gate))
        let detail = try XCTUnwrap(try detail(R.gate))
        XCTAssertEqual(WaveMapWords.spoken(item, state: .gate, detail: detail),
                       "External: Security S1 landed on master, Gate · outside the swarm · holds 61")
        XCTAssertEqual(WaveMapWords.spoken(item, state: .gate, detail: nil), "External: Security S1 landed on master, Gate")
    }

    // MARK: gate

    func testTheGateIsTheDeferredContextTaskAndHoldsTheRest() throws {
        let index = ReleasedTaskIndex(R.review)
        XCTAssertEqual(index.state(R.gate), .gate)
        XCTAssertEqual(index.holds(R.gate), 61)
        XCTAssertEqual(index.tasks(in: .gate).map(\.id), [R.gate])
        XCTAssertEqual(try strip().chips[0].counts[.gate], 1)
    }

    // MARK: card

    private func card(_ id: String, _ review: WireReleaseReview = R.review) throws -> WaveMapCard {
        let map = try map(review)
        return WaveMapCard.make(try XCTUnwrap(map.item(id)), in: map, index: review.state == "review" ? nil : ReleasedTaskIndex(review),
                                receivedAt: R.etaNow, now: R.etaNow)
    }

    func testADoneCardSaysHowLongItTookAndNeverWhoHeldIt() throws {
        let card = try card(R.finished[0])
        XCTAssertEqual(card.chips.map(\.text), ["Done · 31m", "est ~45m", "P1", "New in this plan", "lib-3my"])
        XCTAssertEqual(card.chips.first?.kind, .state(.done))
        XCTAssertEqual(card.chips.last?.kind, .id, "the id comes last")
        XCTAssertFalse(card.chips.contains { $0.text.contains("held") })
        XCTAssertEqual(card.title, "Audit the settings schema")
    }

    func testATaskThatWaitsOnNothingStartsFirst() throws {
        var review = R.review
        review.tasks[0].neededByIDs = ["lib-101", "lib-102"]
        let card = try card(R.finished[0], review)
        XCTAssertNil(card.waitsHeader)
        XCTAssertEqual(card.unblocksHeader, "Starts first · unblocks 2")
        XCTAssertEqual(card.unblocks.map(\.id), ["lib-101", "lib-102"])
        XCTAssertEqual(try self.card(R.finished[1]).unblocksHeader, "Starts first · nothing waits on it")
        XCTAssertFalse([card.waitsHeader, card.unblocksHeader].compactMap { $0 }.joined().lowercased().contains("waits on nothing"))
    }

    func testADependencyNamesTheOtherTasksStateAndWave() throws {
        let card = try card("lib-105")
        XCTAssertEqual(card.waitsHeader, "Waits on 1")
        XCTAssertEqual(card.waitsOn, [.init(id: "lib-101", title: card.waitsOn[0].title, state: .waiting, wave: "Wave 2")])
        XCTAssertEqual(card.unblocksHeader, "Unblocks 4")
        XCTAssertEqual(card.unblocks.map(\.wave), Array(repeating: "Wave 4", count: 4))
        let gate = try self.card("lib-101")
        XCTAssertEqual(gate.waitsOn.first?.state, .gate)
        XCTAssertEqual(gate.waitsOn.first?.wave, "Wave 1")
    }

    func testAGateCardSaysWhatItHolds() throws {
        let card = try card(R.gate)
        XCTAssertEqual(card.gateNote, "Outside the swarm. Holds 61 tasks until it lands.")
        XCTAssertEqual(card.chips.first, .init(text: "Gate", kind: .state(.gate)))
        XCTAssertNil(try self.card(R.finished[0]).gateNote)
    }

    func testTheGateNoteSaysOneTaskNotOneTasks() {
        XCTAssertEqual(WaveMapCard.gateNote(holds: 1), "Outside the swarm. Holds 1 task until it lands.")
        XCTAssertEqual(WaveMapCard.gateNote(holds: 0), "Outside the swarm.")
    }

    /// The gate's own task screen listed nothing: a context task came through with no titles for what
    /// waits on it, so "Needed by" never appeared on the one screen that explains the hold.
    @MainActor func testAContextTasksScreenListsWhatWaitsOnIt() throws {
        let model = IntakeReviewModel(id: UUID(), fetcher: nil)
        model.load(R.review)
        let gate = try XCTUnwrap(model.task(R.gate))
        let needed = try XCTUnwrap(R.review.contextTasks?.first { $0.id == R.gate }).neededByIDs
        XCTAssertFalse(needed.isEmpty)
        XCTAssertEqual(gate.neededBy.count, needed.count)
        XCTAssertFalse(gate.neededBy.contains { needed.contains($0) }, "titles, not node ids")
    }

    func testARunningCardCountsItsMinutes() throws {
        var review = R.review
        review.tasks[3].blocker = nil
        XCTAssertEqual(try card(R.running, review).chips.map(\.text).prefix(2), ["Running · 22m", "est ~40m"])
    }

    func testAReviewCardHasNoStateChip() throws {
        let card = try card(F.store, F.review)
        XCTAssertEqual(card.chips.map(\.text), ["P1", "New in this plan"])
        XCTAssertEqual(card.waitsHeader, "Waits on 2")
        XCTAssertEqual(card.waitsOn.map(\.state), [nil, nil])
        XCTAssertEqual(card.unblocksHeader, "Unblocks 2")
        XCTAssertNil(card.gateNote)
    }

    func testLongDescriptionsOfferMore() {
        XCTAssertFalse(WaveMapCard.needsMore("Short."))
        XCTAssertTrue(WaveMapCard.needsMore(String(repeating: "word ", count: 40)))
        XCTAssertTrue(WaveMapCard.needsMore("One line\nand another"))
    }
}
