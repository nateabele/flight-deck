import FleetKit
import XCTest
@testable import FlightDeck

final class BookmarkRulesTests: XCTestCase {
    private let rules = BookmarkRules(BookmarkPreferences(), home: "/Users/me")

    func testDefaultsTakeDocumentsAndLeaveWorkingFiles() {
        for path in ["/p/a/page.html", "/p/docs/specs/x-design.md", "/p/docs/superpowers/plans/2026-12-14-guided.md",
                     "/p/flake-history-REPORT.md", "/private/tmp/s/scratchpad/auto-fallback-report.md", "/p/.claude/worktrees/w/docs/reports/a.md"] {
            XCTAssertTrue(rules.matches(path), path)
        }
        for path in ["/p/README.md", "/p/docs/HANDOFF.md", "/p/reports/review-brief.md", "/Users/me/.claude-work/projects/x/memory/report.md",
                     "/p/.superpowers/research/a.md", "/p/Sources/Report.swift"] {
            XCTAssertFalse(rules.matches(path), path)
        }
    }

    func testPlanModesOwnPlansAreNeverBookmarkedWhateverThePatternsSay() {
        let all = BookmarkRules(BookmarkPreferences(include: "**/*.md", exclude: ""), home: "/Users/me")
        for path in ["/Users/me/.claude/plans/a.md", "/Users/me/.claude-radify/plans/b.md", "/p/.claude/plans/c.md", "/Users/me/.gemini/tmp/x/plans/d.md"] {
            XCTAssertFalse(all.matches(path), path)
        }
        XCTAssertTrue(all.matches("/p/docs/plans/a.md"))
    }

    func testPatternsSplitOnCommasOutsideBracesAndIgnoreHalfTypedOnes() {
        XCTAssertEqual(BookmarkRules.patterns(in: "*.{a,b}, *.c\n\n d "), ["*.{a,b}", "*.c", "d"])
        XCTAssertFalse(BookmarkRules(BookmarkPreferences(include: "*.{md,ht", exclude: "")).matches("/p/a.md"))
        XCTAssertTrue(BookmarkRules(BookmarkPreferences(include: "~/site/**", exclude: ""), home: "/Users/me").matches("/Users/me/site/a/b.key"))
    }

    func testNamesAreFoundInLinksCodeSpansAndProse() {
        let text = "Done: [the page](docs/a%20b.html#top), `My Notes/plan one.md:12`, and /p/audits/read-path.md. Also see https://x.com/not.html and *.md."
        XCTAssertEqual(BookmarkPaths(extensions: ["md", "html"]).named(in: text), ["docs/a b.html", "My Notes/plan one.md", "/p/audits/read-path.md"])
    }

    func testARelativeNameMeansTheFileTheTurnWrote() {
        let disk: Set = ["/wt/docs/a.md", "/p/docs/a.md"]
        XCTAssertEqual(BookmarkPaths.resolve("docs/a.md", bases: ["/p"], written: ["/wt/docs/a.md"], exists: disk.contains), "/wt/docs/a.md")
        XCTAssertEqual(BookmarkPaths.resolve("docs/a.md", bases: ["/p"], written: [], exists: disk.contains), "/p/docs/a.md")
        XCTAssertNil(BookmarkPaths.resolve("docs/gone.md", bases: ["/p"], written: [], exists: disk.contains))
    }
}

final class BookmarkTurnTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-turn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// The transcript's lines, and what the last one's turn was.
    private func turn(_ lines: [String]) throws -> BookmarkTurn? {
        let file = folder.appendingPathComponent("t.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return BookmarkTurn.claude(transcript: file, offset: lines.dropLast().reduce(0) { $0 + $1.utf8.count + 1 })
    }

    private let human = #"{"type":"user","origin":{"kind":"human"},"message":{"content":"make a report"}}"#
    private let peer = #"{"type":"user","isMeta":true,"origin":{"kind":"peer"},"message":{"content":"<cross-session-message>hi"}}"#
    private let task = #"{"type":"user","origin":{"kind":"task-notification"},"message":{"content":"done"}}"#
    private let result = #"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#
    private let write = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/p/r.md"}}]}}"#
    private let reply = #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"r.md"}]}}"#

    func testAReplyToThePersonCarriesWhatTheTurnWrote() throws {
        XCTAssertEqual(try turn([peer, reply, human, write, result, reply]), BookmarkTurn(isClosing: true, startedByAgent: false, written: ["/p/r.md"]))
    }

    func testAReplyToAnotherAgentIsToldApart() throws {
        XCTAssertEqual(try turn([human, reply, peer, write, result, reply])?.startedByAgent, true)
    }

    func testASwarmAgentsReportOnItsTaskIsNotToThePersonButAnAnswerToThemIs() throws {
        let launched = #"{"type":"user","origin":{"kind":"human"},"message":{"content":"<pasted_content id=\"a\">\nYour task is fd-12: Write the contract."}}"#
        let reload = #"{"type":"user","message":{"content":"<command-name>/reload-plugins</command-name>"}}"#
        XCTAssertEqual(try turn([launched, write, reload, reply])?.startedByAgent, true)
        XCTAssertEqual(try turn([launched, reply, human, write, reply])?.startedByAgent, false)
    }

    func testAFinishedBackgroundTaskBelongsToWhoeverAsked() throws {
        XCTAssertEqual(try turn([human, write, result, reply, task, reply]), BookmarkTurn(isClosing: true, startedByAgent: false, written: ["/p/r.md"]))
    }

    func testTextSaidOnTheWayIsNotAClosingReply() throws {
        XCTAssertEqual(try turn([human, reply.replacingOccurrences(of: "end_turn", with: "tool_use")])?.isClosing, false)
    }

    func testATurnLongerThanOneReadIsStillFollowedToItsStart() throws {
        let long = #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(String(repeating: "x", count: 200_000))"}]}}"#
        XCTAssertEqual(try turn([peer, write] + Array(repeating: long, count: 5) + [reply]),
                       BookmarkTurn(isClosing: true, startedByAgent: true, written: ["/p/r.md"]))
    }
}

@MainActor
final class BookmarkServiceTests: XCTestCase {
    private var folder: URL!
    private var now = Date()
    private var preferences = BookmarkPreferences()
    private var published: [[WireBookmark]] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("bookmark-service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("p/reports"), withIntermediateDirectories: true)
        now = Date(); preferences = BookmarkPreferences(); published = []
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func service() -> BookmarkService {
        BookmarkService(directory: folder.appendingPathComponent("state"), preferences: { [unowned self] in preferences },
                        publish: { [unowned self] in published.append($0) }, now: { [unowned self] in now })
    }

    @discardableResult
    private func write(_ name: String, _ text: String = "# A report", modified: Date? = nil) throws -> String {
        let url = folder.appendingPathComponent("p/" + name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified ?? now], ofItemAtPath: url.path)
        return url.path
    }

    private func find(_ path: String, toAgent: Bool = false) throws -> BookmarkFind {
        BookmarkFind(path: path, modified: try XCTUnwrap(BookmarkScanner.modificationDate(path)), at: now,
                     conversationID: UUID().uuidString, projectPath: folder.path + "/p", toAgent: toAgent)
    }

    private func absorb(_ service: BookmarkService, _ finds: BookmarkFind...) async {
        await service.absorb(finds, rules: BookmarkRules(preferences))
    }

    func testAHandedOverReportIsBookmarkedAndAnAgentsNoteToAnotherIsNot() async throws {
        let s = service(), mine = try write("reports/a.md"), theirs = try write("reports/b.md")
        await absorb(s, try find(mine), try find(theirs, toAgent: true))
        XCTAssertEqual(s.rows.map(\.title), ["A report"])
        XCTAssertEqual(s.rows[0].files, [mine])
        XCTAssertTrue(s.rows[0].isNew)
        XCTAssertEqual(published.last, s.rows)
        preferences.onlyRepliesToMe = false
        await absorb(s, try find(theirs, toAgent: true))
        XCTAssertEqual(s.rows.count, 2)
    }

    func testAddingByHandSkipsThePatternsAndFindsTheProject() async throws {
        let s = service(), path = try write("notes/README.md", "# Notes")
        let source = BookmarkSource(conversationID: UUID().uuidString, title: "Dealing")
        let projects = [folder.path, folder.path + "/p", folder.path + "/p/no"]
        func add(_ path: String, title: String? = nil, keep: Bool = false) async -> WireBookmarked? {
            await s.add(WireBookmarkRequest(path: path, title: title, keep: keep), from: source, projects: projects)
        }
        let missing = await add(folder.path + "/none.md"), directory = await add(folder.path)
        XCTAssertNil(missing)
        XCTAssertNil(directory)
        let first = await add(path, title: "  My  notes ", keep: true)
        XCTAssertEqual(first?.added, true)
        XCTAssertEqual(first?.bookmark.title, "My notes")
        XCTAssertEqual(first?.bookmark.projectPath, folder.path + "/p")
        XCTAssertEqual(first?.bookmark.sessionTitle, "Dealing")
        XCTAssertEqual(first?.bookmark.conversationID, source.conversationID.lowercased(), "the search index's spelling")
        XCTAssertEqual(first?.bookmark.isKept, true)
        XCTAssertEqual(published.last?.map(\.title), ["My notes"])

        let again = await add(path, title: "Other")
        XCTAssertEqual(again, WireBookmarked(bookmark: try XCTUnwrap(first?.bookmark), added: false))
        XCTAssertEqual(s.rows.count, 1)

        // Named in a reply later, unchanged: still the same bookmark, under the title it was given.
        now += 60
        preferences.include = "*.md"
        preferences.exclude = ""
        await absorb(s, try find(path))
        XCTAssertEqual(s.rows.map(\.title), ["My notes"])

        // Removed, then asked for again: asking beats the memory of the removal.
        s.perform(.remove, on: s.rows[0].id)
        let back = await add(path)
        XCTAssertEqual(back?.added, true)
        XCTAssertEqual(back?.bookmark.title, "Notes")
        try FileManager.default.removeItem(atPath: path)
        XCTAssertEqual(s.location(of: try XCTUnwrap(back).bookmark.id)?.isSavedCopy, true)
    }

    func testAProjectNotOpenIsTheMainCheckout() throws {
        let main = folder.path + "/p"
        try FileManager.default.createDirectory(atPath: main + "/.git/worktrees/w", withIntermediateDirectories: true)
        let inTree = (try write("../w/reports/a.md") as NSString).standardizingPath
        try "gitdir: \(main)/.git/worktrees/w\n".write(toFile: folder.path + "/w/.git", atomically: true, encoding: .utf8)
        XCTAssertEqual(BookmarkIdentity(path: inTree).project(among: []), main)
        XCTAssertEqual(BookmarkIdentity(path: main + "/reports/a.md").project(among: []), main)
        XCTAssertEqual(BookmarkIdentity(path: "/nowhere/x/a.md").project(among: []), "/nowhere/x")
    }

    func testHTMLAndMarkdownOfOneReportAreOneBookmarkWithThePageFirst() async throws {
        let s = service(), md = try write("reports/a.md"), html = try write("reports/a.html", "<title>A &amp; B</title>")
        await absorb(s, try find(md), try find(html))
        XCTAssertEqual(s.rows.map(\.files), [[html, md]])
        XCTAssertEqual(s.rows[0].title, "A & B")
    }

    func testAWorktreesReportFollowsItsMerge() async throws {
        let s = service(), main = folder.path + "/p"
        try FileManager.default.createDirectory(atPath: main + "/.git/worktrees/w", withIntermediateDirectories: true)
        let inTree = try write("../w/reports/a.md")
        try "gitdir: \(main)/.git/worktrees/w\n".write(toFile: folder.path + "/w/.git", atomically: true, encoding: .utf8)
        await absorb(s, try find((inTree as NSString).standardizingPath))
        let merged = try write("reports/a.md")
        try FileManager.default.removeItem(atPath: folder.path + "/w")
        let location = s.location(of: s.rows[0].id)
        XCTAssertEqual(location?.url.path, merged)
        XCTAssertEqual(location?.isSavedCopy, false)
        XCTAssertEqual(location?.scope.path, main)
        now += 60
        try write("reports/a.md", modified: now)
        await absorb(s, try find(merged))
        XCTAssertEqual(s.rows.count, 1, "the merged file is the same document")
    }

    func testADeletedDocumentOpensFromTheSavedCopyWithItsAssets() async throws {
        let s = service()
        try write("reports/img/a.png", "png")
        let html = try write("reports/a.html", #"<img src="img/a.png"><script src="https://x.com/y.js"></script><img src="../../secret.png">"#)
        await absorb(s, try find(html))
        try FileManager.default.removeItem(atPath: folder.path + "/p")
        s.refresh()
        XCTAssertTrue(s.rows[0].isSavedCopy)
        let copy = try XCTUnwrap(s.location(of: s.rows[0].id))
        XCTAssertTrue(copy.isSavedCopy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.scope.path + "/img/a.png"))
        guard case .success(let chunk) = await s.read(s.rows[0].id, path: nil, offset: 0, limit: 9, maxPixel: nil) else { return XCTFail("no bytes") }
        XCTAssertEqual(chunk.data, Data("<img src=".utf8))
    }

    func testOpeningRestartsTheCountAndUnopenedOnesFallOffUnlessKept() async throws {
        let s = service()
        for name in ["opened", "kept", "ignored"] { await absorb(s, try find(try write("reports/\(name).md", "# \(name)"))) }
        func id(_ title: String) throws -> UUID { try XCTUnwrap(s.rows.first { $0.title == title }).id }
        s.perform(.keep, on: try id("kept"))
        now += 10 * 86_400
        s.perform(.opened, on: try id("opened"))
        XCTAssertFalse(try XCTUnwrap(s.rows.first { $0.title == "opened" }).isNew)
        now += 5 * 86_400
        await absorb(s, try find(try write("reports/later.md", "# later")))
        XCTAssertEqual(Set(s.rows.map(\.title)), ["opened", "kept", "later"])
        XCTAssertNil(try XCTUnwrap(s.rows.first { $0.title == "kept" }).expiresAt)
    }

    func testARemovedDocumentStaysAwayUntilItChanges() async throws {
        let s = service(), path = try write("reports/a.md")
        await absorb(s, try find(path))
        let id = s.rows[0].id
        s.perform(.remove, on: id)
        XCTAssertEqual(s.rows, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "removing a bookmark never touches the file")
        now += 60
        await absorb(s, try find(path))
        XCTAssertEqual(s.rows, [], "named again, not changed")
        s.perform(.restore, on: id)
        XCTAssertEqual(s.rows.map(\.id), [id])
        s.perform(.remove, on: id)
        now += 60
        try write("reports/a.md", "# Rewritten", modified: now)
        await absorb(s, try find(path))
        XCTAssertEqual(s.rows.map(\.title), ["Rewritten"])
    }

    func testTheListsHighlightFollowsTheQueryTheArrowsAndARemoval() async throws {
        let s = service()
        for name in ["one", "two", "three"] {
            now += 1
            await absorb(s, try find(try write("reports/\(name).md", "# \(name)")))
        }
        let list = BookmarksListModel(service: s)
        func title() -> String? { list.rows.first { $0.id == list.selected }?.title }
        list.open()
        XCTAssertEqual(title(), "three", "Return opens the newest")
        list.move(by: -1)
        XCTAssertEqual(title(), "three")
        list.move(by: 1)
        XCTAssertEqual(title(), "two")
        list.perform(.remove, on: try XCTUnwrap(list.selected))
        XCTAssertEqual(title(), "one")
        list.query = "thr"
        XCTAssertEqual(title(), "three")
        list.query = "nothing"
        XCTAssertNil(list.selected)
        list.open()
        XCTAssertEqual(list.rows.count, 2)
    }

    func testTheListFindsTitlesFirstThenTheTextInside() async throws {
        let s = service()
        now += 1
        await absorb(s, try find(try write("reports/inside.md", "# Weekly notes\n\nThe zebra crossing moved.")))
        now += 1
        await absorb(s, try find(try write("reports/titled.md", "# Zebra plan\n\nNothing else.")))
        let list = BookmarksListModel(service: s)
        list.open()
        list.query = "zebra"
        XCTAssertEqual(list.rows.map(\.title), ["Zebra plan"], "before the text is read, only names match")
        await list.textsRead()
        XCTAssertEqual(list.rows.map(\.title), ["Zebra plan", "Weekly notes"])
        XCTAssertEqual(list.hits.last?.snippet?.text, "# Weekly notes The zebra crossing moved.")
        XCTAssertEqual(list.rows.first { $0.id == list.selected }?.title, "Zebra plan", "the highlight stays on the title match")
    }

    func testNamingAnUnchangedDocumentAgainIsNotNews() async throws {
        let s = service(), path = try write("reports/a.md")
        await absorb(s, try find(path))
        let first = s.rows[0]
        s.perform(.opened, on: first.id)
        now += 60
        await absorb(s, try find(path))
        XCTAssertFalse(s.rows[0].isNew)
        XCTAssertEqual(s.rows[0].producedAt, first.producedAt)
        now += 60
        try write("reports/a.md", "# Second draft", modified: now)
        await absorb(s, try find(path))
        XCTAssertTrue(s.rows[0].isNew)
        XCTAssertEqual(s.rows[0].title, "Second draft")
    }

    func testTheListSurvivesARelaunchAndAnUnreadableFileIsSetAside() async throws {
        let s = service()
        await absorb(s, try find(try write("reports/a.md")))
        XCTAssertEqual(service().rows, s.rows)
        let state = folder.appendingPathComponent("state")
        try "nonsense".write(to: state.appendingPathComponent("bookmarks.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(service().rows, [])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: state.path).contains { $0.contains("unreadable") })
    }

    func testTheWholePathFromAnIndexedReplyToABookmark() async throws {
        let path = try write("reports/a.md")
        let transcript = folder.appendingPathComponent("t.jsonl")
        let human = #"{"type":"user","origin":{"kind":"human"},"message":{"content":"report"}}"# + "\n"
        try (human + #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[]}}"# + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        let index = try SQLiteSearchIndex(at: folder.appendingPathComponent("index.sqlite"))
        let ref = TranscriptRef(url: transcript, projectPath: folder.path + "/p", accountHome: folder, workingDirectory: folder.path + "/p",
                                conversationID: "c", agent: .claude, provenance: nil, indexedName: nil, modified: now)
        try index.ingest([IndexedMessage(conversationID: "c", role: .assistant, text: "Wrote `reports/a.md`.", timestamp: now, offset: human.utf8.count)],
                         for: ref, offset: nil)
        let replies = try index.replies(after: 0, since: now.addingTimeInterval(-60))
        let result = BookmarkScanner.scan(replies, cursor: 0, extensions: ["md"], now: now)
        XCTAssertEqual(result.finds.map(\.path), [path])
        XCTAssertEqual(result.cursor, try index.lastRow())
    }

    func testAnAgentThatDoesNotMarkItsTurnsEndIsWaitedFor() throws {
        let path = try write("reports/a.md")
        func reply(_ age: TimeInterval, next: String?) -> BookmarkReply {
            BookmarkReply(row: 7, conversationID: "c", projectPath: "", text: path, at: now.addingTimeInterval(-age), transcript: "", offset: 0,
                          agent: "codex", workingDirectory: "", nextRole: next)
        }
        func scan(_ r: BookmarkReply) -> BookmarkScanner.Result { BookmarkScanner.scan([r], cursor: 3, extensions: ["md"], now: now) }
        XCTAssertTrue(scan(reply(1, next: nil)).isPending)
        XCTAssertEqual(scan(reply(1, next: nil)).cursor, 3, "the row must be read again")
        XCTAssertEqual(scan(reply(60, next: nil)).finds.count, 1)
        XCTAssertEqual(scan(reply(60, next: "assistant")).finds, [])
    }

    func testAFileOnlyCitedIsNotBookmarked() throws {
        let path = try write("reports/old.md", modified: now.addingTimeInterval(-30 * 86_400))
        let cited = BookmarkReply(row: 1, conversationID: "c", projectPath: "", text: "As \(path) says", at: now, transcript: "", offset: 0,
                                  agent: "codex", workingDirectory: "", nextRole: "user")
        XCTAssertEqual(BookmarkScanner.scan([cited], cursor: 0, extensions: ["md"], now: now).finds, [])
    }
}

@MainActor
final class OverlayPanelTests: XCTestCase {
    private final class Panel: OverlayPanel {
        var log: [String] = []
        override func willPresent() { log.append("up") }
        override func didDismiss() { log.append("down") }
    }

    /// ⇧⌘B over an open ⌘K: one card, one scrim, and Esc leaves nothing behind.
    func testOpeningOneOverlayClosesTheOther() {
        let host = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        let first = Panel(), second = Panel()
        first.present(over: host)
        second.present(over: host)
        XCTAssertEqual(first.log, ["up", "down"])
        XCTAssertEqual(host.childWindows, [second])
        XCTAssertEqual(second.frame, host.frame)
        second.dismiss()
        second.dismiss()
        XCTAssertEqual(second.log, ["up", "down"])
        XCTAssertEqual(host.childWindows ?? [], [])
        host.orderOut(nil)
    }
}

final class DocumentMarginsTests: XCTestCase {
    func testEachModeIsItsOwnMarginAndNoneSqueezesTheTextAway() {
        XCTAssertEqual(DocumentMargins(mode: .fixed, points: 100).css, "min(100px, 35vw)")
        XCTAssertEqual(DocumentMargins(mode: .flex, share: 12.34).css, "max(28px, 12.3vw)")
        XCTAssertEqual(DocumentMargins(mode: .full, points: 300, share: 30).css, "28px")
        XCTAssertEqual(DocumentMargins(mode: .flex, share: 90).css, "max(28px, 35.0vw)")
    }

    func testAStoredPreferencesFromBeforeThemStillLoads() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            Preferences(bookmarks: BookmarkPreferences(include: "*.x")))) as? [String: Any])
        XCTAssertNil(object["documentMargins"])
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: object)).bookmarks?.include, "*.x")
        object["documentMargins"] = ["mode": "fixed", "points": 80, "share": 10]
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: object)).documentMargins,
                       DocumentMargins(mode: .fixed, points: 80, share: 10))
    }
}

final class BookmarkMarkdownTests: XCTestCase {
    func testBlocks() {
        XCTAssertEqual(BookmarkMarkdown.body("# A *b*\n\ntext\nmore\n\n- one\n  - two\n- [x] three\n"),
                       "<h1 id=\"a-b\">A <em>b</em></h1>\n<p>text\nmore</p>\n<ul><li>one\n<ul><li>two</li></ul></li>\n<li><input type=\"checkbox\" disabled checked> three</li></ul>")
        XCTAssertEqual(BookmarkMarkdown.body("| a | b |\n|---|--:|\n| `x|y` | 2 |"),
                       "<div class=\"table\"><table><tr><th>a</th><th style=\"text-align:right\">b</th></tr><tr><td><code>x|y</code></td><td style=\"text-align:right\">2</td></tr></table></div>")
        XCTAssertEqual(BookmarkMarkdown.body("```swift\na < b\n\n# no\n```"), "<pre><code>a &lt; b\n\n# no</code></pre>")
        XCTAssertEqual(BookmarkMarkdown.body("3. c\n4. d"), "<ol start=\"3\"><li>c</li>\n<li>d</li></ol>")
    }

    func testInlineKeepsCodeAndLinksWholeAndNeverRunsHTML() {
        XCTAssertEqual(BookmarkMarkdown.inline("`**a**` **b** snake_case_name"), "<code>**a**</code> <strong>b</strong> snake_case_name")
        XCTAssertEqual(BookmarkMarkdown.inline("[`x` y](a_b_c.md)"), "<a href=\"a_b_c.md\"><code>x</code> y</a>")
        XCTAssertEqual(BookmarkMarkdown.inline("<script>x</script> [a](javascript:x)"), "&lt;script&gt;x&lt;/script&gt; <a href=\"#\">a</a>")
        XCTAssertEqual(BookmarkMarkdown.inline("see https://a.com/b_c_d."), "see <a href=\"https://a.com/b_c_d\">https://a.com/b_c_d</a>.")
    }
}
