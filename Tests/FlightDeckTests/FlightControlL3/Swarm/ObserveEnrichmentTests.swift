import XCTest
import IntakeKit
@testable import FlightDeck

/// Observe's projection gets three facts it could not read for itself: who else waits on a file
/// (an agent that said BLOCKED: on it), when each agent was last active (from its tab), and who declared BLOCKED:.
final class ObserveEnrichmentTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let reservation = FlywheelReadCommands.RawReservation(file: "Sources/*.swift", holder: "GreenFox",
                                                                  since: Date(timeIntervalSince1970: 1_790_000_000 - 360), waiters: [])

    func testAContestBecomesAWaiterOnTheMatchingReservation() {
        let contest = Contest(file: "Sources/Foo.swift", holder: "GreenFox", heldSince: nil, message: "m", at: now)
        let snapshot = ObserveEnrichment.enrich(
            FlywheelSnapshot(agents: [], beads: [], reservations: [reservation], depEdges: [], events: nil),
            contests: ["BlueLake": contest], activity: [:], blocked: [])
        XCTAssertEqual(snapshot.reservations?.first?.waiters, ["BlueLake"])
    }

    func testActivityStandsInForAMissingEventsLane() {
        let snapshot = ObserveEnrichment.enrich(
            FlywheelSnapshot(agents: [], beads: [], reservations: [], depEdges: [], events: nil),
            contests: [:], activity: ["GreenFox": now - 1_200], blocked: ["BlueLake"])
        XCTAssertEqual(snapshot.events, [FlywheelReadCommands.RawEvent(agent: "GreenFox", kind: "activity", at: now - 1_200)])
        XCTAssertEqual(snapshot.declaredBlocked, ["BlueLake"])
    }

    func testARealEventsLaneIsLeftAlone() {
        let real = [FlywheelReadCommands.RawEvent(agent: "A", kind: "x", at: now)]
        let snapshot = ObserveEnrichment.enrich(
            FlywheelSnapshot(agents: [], beads: [], reservations: [], depEdges: [], events: real),
            contests: [:], activity: ["A": now - 9_999], blocked: [])
        XCTAssertEqual(snapshot.events, real)
    }

    func testAContestAddsToTheWaitersTheLocksAlreadyKnow() {
        var known = reservation
        known = .init(file: known.file, holder: known.holder, since: known.since, waiters: ["RedStone", "BlueLake"])
        let contest = Contest(file: "Sources/Foo.swift", holder: "GreenFox", heldSince: nil, message: "m", at: now)
        func waiters(_ contests: [String: Contest]) -> [String]? {
            ObserveEnrichment.enrich(FlywheelSnapshot(agents: [], beads: [], reservations: [known], depEdges: [], events: nil),
                                     contests: contests, activity: [:], blocked: []).reservations?.first?.waiters
        }
        XCTAssertEqual(waiters(["BlueLake": contest, "GoldViper": contest]), ["BlueLake", "GoldViper", "RedStone"])
        XCTAssertEqual(waiters([:]), ["BlueLake", "RedStone"])
    }
}

/// A path or a name from the lock table can hold anything: a hand-run tab's lock is under its title.
@MainActor
final class ObserveShownTextTests: XCTestCase {
    private let path = "Sources/a\nb\u{202E}.swift"
    private let agent = "Evil\u{1B}[31m\n" + String(repeating: "x", count: 80)
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func check(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" || $0 == "\n" }, text.debugDescription, file: file, line: line)
        XCTAssertFalse(text.contains(String(repeating: "x", count: 70)), "the name is cut", file: file, line: line)
    }

    func testTheDrawerShowsOddTextSafely() {
        let wait = FlywheelProjection.Reservation(file: path, holder: agent, since: now, waiters: ["BlueLake"])
        func rows(holds: [String], waitsOn: [FlywheelProjection.Reservation]) -> [ObserveLaneRow] {
            ObserveLaneModel.lanes(for: .init(name: "BlueLake", bead: nil, status: .active, holds: holds, waitsOn: waitsOn), unavailable: [])
        }
        for row in rows(holds: [path], waitsOn: []) + rows(holds: [], waitsOn: [wait]) { check(row.detail) }
        XCTAssertTrue(rows(holds: [path], waitsOn: [])[1].detail.contains("Sources/a?b?.swift"))
    }

    func testTheNotificationShowsOddTextSafely() throws {
        final class Recording: Notifying {
            var texts: [String] = []
            func requestAuthorization() {}
            func notify(sessionID: UUID, title: String, subtitle: String, body: String) { texts += [title, body] }
            func withdraw(sessionID: UUID) {}
        }
        let recording = Recording()
        let notifier = FlywheelNotifier(notifier: recording)
        var asked: [String] = []
        notifier.route = { asked.append($1); return UUID() }
        notifier.evaluate(projectsByKey: ["/p": FlywheelProjection(
            agents: [], reservations: [.init(file: path, holder: agent, since: now, waiters: [agent])], depEdges: [], beadsByID: [:], lanesUnavailable: [])])
        XCTAssertEqual(recording.texts.count, 2)
        recording.texts.forEach { check($0) }
        XCTAssertEqual(asked, [agent], "the tab is found by its real name")
    }

    func testTheContestLinesShowOddTextSafely() {
        for line in SwarmAnnotations.contestLines(Contest(file: path, holder: agent, heldSince: now, message: "a\u{1B}b", at: now), now: now) { check(line) }
    }
}
