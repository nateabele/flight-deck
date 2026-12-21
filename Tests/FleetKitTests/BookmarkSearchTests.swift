import FleetKit
import XCTest

/// The bookmarks card's search, ranked as ⌘K ranks: titles first by match quality, then the
/// other names, then the documents' text.
final class BookmarkSearchTests: XCTestCase {
    private func row(_ title: String, project: String = "larkspur", session: String = "Engine audit",
                     file: String = "/p/doc.md") -> WireBookmark {
        WireBookmark(id: UUID(), title: title, files: [file], projectName: project, projectPath: "/p",
                     sessionTitle: session, conversationID: "c", producedAt: Date(timeIntervalSince1970: 1_000),
                     isNew: false, isKept: false, expiresAt: nil, isSavedCopy: false)
    }

    func testNothingTypedKeepsTheListAsItIs() {
        let rows = [row("B"), row("A")]
        XCTAssertEqual(BookmarkSearch.rank(rows, query: "  ", texts: [:]).map(\.bookmark.id), rows.map(\.id))
    }

    func testTitlesComeFirstByMatchQualityThenNamesThenText() {
        let inText = row("Release notes")
        let inSession = row("Weekly report", session: "Infra cleanup")
        let fuzzy = row("Interface fragments")      // i-n-f-r-a in order, no word starts with it
        let wordStart = row("On-premise infra")
        let prefix = row("Infra review")
        let none = row("Lunch menu")
        let rows = [inText, inSession, fuzzy, wordStart, prefix, none]
        let texts = [inText.id: "We moved the infra to the new region.", none.id: "soup and bread"]

        let ranked = BookmarkSearch.rank(rows, query: "infra", texts: texts)

        XCTAssertEqual(ranked.map(\.bookmark.title),
                       ["On-premise infra", "Infra review", "Interface fragments", "Weekly report", "Release notes"])
        XCTAssertEqual(ranked.map(\.kind), [.title(.prefix), .title(.prefix), .title(.fuzzy), .name, .text])
    }

    func testTheListsOwnOrderBreaksTiesWithinATier() {
        let newer = row("Infra B"), older = row("Infra A")
        XCTAssertEqual(BookmarkSearch.rank([newer, older], query: "infra", texts: [:]).map(\.bookmark.id), [newer.id, older.id])
    }

    func testATitleMatchMarksWhereItMatched() throws {
        let hit = try XCTUnwrap(BookmarkSearch.rank([row("Infra review")], query: "review", texts: [:]).first)
        XCTAssertEqual(hit.titleRanges.map { String(hit.bookmark.title[$0]) }, ["review"])
    }

    func testTextNeedsEveryWordAndShowsASnippetAroundTheFirst() throws {
        let doc = row("Notes")
        let text = String(repeating: "filler words here. ", count: 20) + "The cache\nis   warmed at boot, then the index loads."
        let texts = [doc.id: text]

        XCTAssertTrue(BookmarkSearch.rank([doc], query: "cache banana", texts: texts).isEmpty)
        let hit = try XCTUnwrap(BookmarkSearch.rank([doc], query: "CACHE index", texts: texts).first)
        XCTAssertEqual(hit.kind, .text)
        let snippet = try XCTUnwrap(hit.snippet)
        XCTAssertTrue(snippet.text.contains("The cache is warmed at boot"), snippet.text)
        XCTAssertTrue(snippet.text.hasPrefix("…"), "cut from the middle of the text: \(snippet.text)")
        XCTAssertFalse(snippet.text.contains("\n"))
        XCTAssertEqual(snippet.ranges.map { snippet.text[$0].lowercased() }.sorted(), ["cache", "index"])
    }

    func testEveryWordOfTheQueryMayBeSpreadOverTheNames() {
        let doc = row("Query options", file: "/p/audits/query-options.html")
        XCTAssertEqual(BookmarkSearch.rank([doc], query: "engine query", texts: [:]).first?.kind, .name)
    }

    func testALongTitlesMatchGoesBelowText() {
        let long = row(String(repeating: "a long title about many things ", count: 3) + "with infra at the end")
        let doc = row("Report")
        let ranked = BookmarkSearch.rank([long, doc], query: "infra", texts: [doc.id: "infra moved"])
        XCTAssertEqual(ranked.map(\.bookmark.id), [doc.id, long.id])
    }
}
