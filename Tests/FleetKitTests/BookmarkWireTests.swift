import FleetKit
import XCTest

final class BookmarkWireTests: XCTestCase {
    private func row(_ title: String = "Query options", at: Date = Date(timeIntervalSince1970: 1_000), expires: Date? = nil) -> WireBookmark {
        WireBookmark(id: UUID(), title: title, files: ["/p/audits/query-options.html"], projectName: "larkspur", projectPath: "/p",
                     sessionTitle: "Engine audit", conversationID: "c", producedAt: at, isNew: true, isKept: false,
                     expiresAt: expires, isSavedCopy: false)
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    func testEventCommandAndRequestSurviveTheWire() throws {
        let event = FleetEvent.bookmarksChanged([row()])
        XCTAssertEqual(try roundTrip(event), event)
        let add = ClientFrame.req(cid: 3, .bookmarkAdd(WireBookmarkRequest(path: "/p/a.md", title: "A", session: UUID(), keep: true)))
        XCTAssertEqual(try roundTrip(add), add)
        let added = ServerFrame.bookmarked(cid: 3, WireBookmarked(bookmark: row(), added: true))
        XCTAssertEqual(try roundTrip(added), added)
        let command = FleetCommand.bookmark(id: UUID(), action: .remove)
        XCTAssertEqual(try roundTrip(ClientFrame.cmd(cid: 1, command)), .cmd(cid: 1, command))
        for path in [nil, "/p/a.css"] {
            let request = ClientFrame.req(cid: 2, .bookmarkRead(id: UUID(), path: path, offset: 5, limit: 9, maxPixel: nil))
            XCTAssertEqual(try roundTrip(request), request)
        }
    }

    func testAnOlderMacsSnapshotHasNoBookmarksRatherThanAnEmptyList() throws {
        XCTAssertNil(try JSONDecoder().decode(FleetSnapshot.self, from: Data(#"{"projects":[]}"#.utf8)).bookmarks)
        XCTAssertEqual(FleetSnapshot.empty.applying([.bookmarksChanged([])]).bookmarks, [])
    }

    func testOnlyTheLastListInAGapIsReplayed() {
        let last = FleetEvent.bookmarksChanged([row("b")])
        XCTAssertEqual(FleetReplay.fold([.bookmarksChanged([row("a")]), last]), [last])
    }

    func testSearchNeedsEveryWordAndSeesFileAndSession() {
        XCTAssertTrue(row().matches(""))
        XCTAssertTrue(row().matches("engine QUERY"))
        XCTAssertTrue(row().matches(".html"))
        XCTAssertFalse(row().matches("query banana"))
    }

    func testWarnsOnlyInTheLastThreeDays() {
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(row(expires: now.addingTimeInterval(1.5 * 86_400)).daysLeft(now: now), 2)
        XCTAssertNil(row(expires: now.addingTimeInterval(4 * 86_400)).daysLeft(now: now))
        XCTAssertNil(row().daysLeft(now: now))
    }
}
