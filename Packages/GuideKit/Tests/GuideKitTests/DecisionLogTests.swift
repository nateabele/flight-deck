import XCTest
@testable import GuideKit

final class DecisionLogTests: XCTestCase {
    var root: URL!
    var project: GuideProject { GuideProject(root: root) }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("decisions-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".guide"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func decision(_ what: String, why: String = "free tier", instead: String? = "Clerk", at t: TimeInterval = 1_797_000_000) -> Decision {
        Decision(date: Date(timeIntervalSince1970: t), what: what, why: why, instead: instead, undo: "say \"use Clerk\"")
    }

    func testRenderIsTheFixedFormat() {
        let d = decision("Use Supabase auth")
        XCTAssertEqual(DecisionLog.render(d), """
        ## 2026-12-11T14:40:00Z — Use Supabase auth
        - Why: free tier
        - Instead of: Clerk
        - To change: say "use Clerk"


        """)   // two blank lines: Swift drops the literal's last newline, and the entry ends in a blank line
    }

    func testRenderOmitsInsteadOfWhenNil() {
        XCTAssertFalse(DecisionLog.render(decision("Use Supabase auth", instead: nil)).contains("Instead of"))
    }

    func testAppendCreatesTheFileWithAHeader() throws {
        try DecisionLog.append(decision("Use Supabase auth"), to: project)
        let text = try String(contentsOf: project.decisionsURL, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("# Decisions\n\n## 2026-12-11T14:40:00Z — Use Supabase auth\n"))
    }

    func testAppendThenParseRoundTripsInOrder() throws {
        let first = decision("Use Supabase auth")
        let second = decision("Host on Fly", why: "close to users", instead: nil, at: 1_797_000_600)
        try DecisionLog.append(first, to: project)
        try DecisionLog.append(second, to: project)
        XCTAssertEqual(DecisionLog.entries(in: project), [first, second])
    }

    func testAFieldWithANewlineCannotForgeAnEntry() throws {
        try DecisionLog.append(decision("Use Supabase auth", why: "a\n## 2020 — fake"), to: project)
        let entries = DecisionLog.entries(in: project)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.why, "a ## 2020 — fake")
    }

    func testAnEmptyWhatIsRefused() throws {
        try DecisionLog.append(decision("Use Supabase auth"), to: project)
        let before = try Data(contentsOf: project.decisionsURL)
        XCTAssertThrowsError(try DecisionLog.append(decision("  \n"), to: project)) {
            XCTAssertEqual($0 as? DecisionError, .emptyField("what"))
        }
        XCTAssertEqual(try Data(contentsOf: project.decisionsURL), before)
    }

    func testAnEmptyWhyOrUndoIsRefusedWithoutCreatingTheFile() {
        XCTAssertThrowsError(try DecisionLog.append(decision("x", why: ""), to: project)) {
            XCTAssertEqual($0 as? DecisionError, .emptyField("why"))
        }
        var d = decision("x"); d.undo = " "
        XCTAssertThrowsError(try DecisionLog.append(d, to: project)) {
            XCTAssertEqual($0 as? DecisionError, .emptyField("undo"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.decisionsURL.path))
    }

    func testAnUnreadableLogIsNeverOverwritten() throws {
        try DecisionLog.append(decision("Use Supabase auth"), to: project)
        let url = project.decisionsURL
        let before = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        XCTAssertThrowsError(try DecisionLog.append(decision("Host on Fly"), to: project))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testAnEmptyInsteadRendersNoLine() {
        XCTAssertFalse(DecisionLog.render(decision("Use Supabase auth", instead: "  \n")).contains("Instead of"))
        XCTAssertFalse(DecisionLog.render(decision("Use Supabase auth", instead: "")).contains("Instead of"))
    }

    func testAWhatContainingTheSeparatorRoundTrips() throws {
        let d = decision("Use A — not B")
        try DecisionLog.append(d, to: project)
        XCTAssertEqual(DecisionLog.entries(in: project), [d])
    }

    func testConcurrentAppendsLoseNothingAndLeaveNoLockFile() throws {
        let count = 40
        let p = project
        var failures = 0
        let gate = NSLock()
        DispatchQueue.concurrentPerform(iterations: count) { i in
            do { try DecisionLog.append(self.decision("Choice \(i)", at: 1_797_000_000 + TimeInterval(i)), to: p) }
            catch { gate.lock(); failures += 1; gate.unlock() }
        }
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(Set(DecisionLog.entries(in: p).map(\.what)), Set((0..<count).map { "Choice \($0)" }))
        XCTAssertEqual(DecisionLog.entries(in: p).count, count)
        // The lock is on the directory, so nothing for a repo to commit besides the log itself.
        let names = try FileManager.default.contentsOfDirectory(atPath: p.guideDirectory.path)
        XCTAssertEqual(names, ["decisions.md"])
    }

    func testNoFileMeansNoEntries() {
        XCTAssertEqual(DecisionLog.entries(in: project), [])
    }
}
