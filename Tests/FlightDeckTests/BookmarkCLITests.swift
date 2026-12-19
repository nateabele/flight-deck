import FleetKit
import XCTest
@testable import FlightDeckCLI

/// `flightdeck bookmark`: what it takes, what it asks the app, and what it prints.
@MainActor
final class BookmarkCLITests: XCTestCase {
    private let tab = UUID(), other = UUID()
    private var out: [String] = [], err: [String] = [], code: Int32?
    private var held: [CLIRunner] = []
    private let rows = ["/w/a/r.md", "/w/a/s.md"].enumerated().map { index, path in
        WireBookmark(id: UUID(uuidString: "ABCD000\(index)-0000-0000-0000-000000000000")!, title: "T\(index)", files: [path], projectName: "a",
                     projectPath: "/w/a", sessionTitle: "", conversationID: "", producedAt: Date(), isNew: false, isKept: index == 1,
                     expiresAt: nil, isSavedCopy: false)
    }

    private func run(_ args: String..., isTTY: Bool = false) throws -> FakeTransport {
        out = []; err = []; code = nil
        let t = FakeTransport()
        let runner = CLIRunner(invocation: try CLIArguments.parse(args), transport: t,
                               context: CLIContext(selfID: tab, cwd: "/w/a", json: false, isTTY: isTTY),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { _, _ in })
        held.append(runner)
        runner.run()
        t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: [
            WireProject(id: UUID(), name: "a", path: "/w/a", sessions: [WireSession(id: other, title: "beta", agent: "claude", activity: "idle")]),
        ], bookmarks: rows), reason: .initial))
        return t
    }

    func testAddSendsAnAbsolutePathAndThisTab() throws {
        let t = try run("bookmark", "add", "docs/../r.md")
        guard case .req(let cid, .bookmarkAdd(let sent)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(sent, WireBookmarkRequest(path: "/w/a/r.md", session: tab))
        t.push(.bookmarked(cid: cid, WireBookmarked(bookmark: rows[0], added: false)))
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out, [rows[0].id.uuidString])
        XCTAssertEqual(err, ["flightdeck: already bookmarked as \"T0\"; nothing changed"])
    }

    func testAddTakesATitleATabAndKeep() throws {
        let t = try run("bookmark", "add", "/x.md", "--title", "X", "--session", "beta", "--keep")
        guard case .req(let cid, .bookmarkAdd(let sent)) = t.sent.last else { return XCTFail("\(t.sent)") }
        XCTAssertEqual(sent, WireBookmarkRequest(path: "/x.md", title: "X", session: other, keep: true))
        t.push(.err(cid: cid, code: "not_found", message: "There is no file at /x.md."))
        XCTAssertNotEqual(code, 0)
        XCTAssertTrue(err.joined().contains("There is no file at /x.md."), "\(err)")
    }

    func testRemoveFindsByPathOrIDAndNeverGuesses() throws {
        for token in ["r.md", "/w/a/r.md", "abcd0000", rows[0].id.uuidString] {
            guard case .cmd(_, let command) = try run("bookmark", "remove", token).sent.last else { return XCTFail(token) }
            XCTAssertEqual(command, .bookmark(id: rows[0].id, action: .remove), token)
        }
        for token in ["abcd", "nope.md"] {
            XCTAssertTrue(try run("bookmark", "remove", token).sent.isEmpty, token)
            XCTAssertEqual(code, 2, token)
        }
    }

    func testListIsATableForAPersonAndJSONForAScript() throws {
        _ = try run("bookmark", "list", isTTY: true)
        XCTAssertEqual(out, ["ABCD0000  T0  (a, now)\n          /w/a/r.md\nABCD0001  T1  (a, now, kept)\n          /w/a/s.md"])
        _ = try run("bookmark", "list")
        XCTAssertEqual(try JSONDecoder().decode([WireBookmark].self, from: Data(out[0].utf8)).map(\.id), rows.map(\.id))
    }

    func testMistakesAreNamed() {
        for bad in [["bookmark"], ["bookmark", "add"], ["bookmark", "add", "a", "--bogus"], ["bookmark", "remove"], ["bookmark", "list", "x"], ["bookmark", "zap"]] {
            XCTAssertThrowsError(try CLIArguments.parse(bad), "\(bad)")
        }
    }
}
