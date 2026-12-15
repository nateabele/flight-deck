import XCTest
@testable import FlightDeck

/// What the app wrote, after the filter: its own words are there and nobody else's are.
final class BugReportVocabularyTests: XCTestCase {
    private static let issued = "5B0E1F8A-1111-4222-8333-444455556666"
    private static var identity: BugReportRedactor.Identity {
        var who = BugReportRedactorTests.identity
        who.issued = [issued.lowercased()]
        who.accounts = [.init(id: "0A0A0A0A-1111-4222-8333-444455556666", label: "account-1", names: ["Harbor"])]
        who.projects.append(.init(path: "/Users/quillon/work/target", label: "project-5"))
        return who
    }
    private let redactor = BugReportRedactor(identity)

    private func check(_ raw: String, _ expected: String, line: UInt = #line) {
        XCTAssertEqual(redactor.line(raw), expected, line: line)
    }

    /// The build writes the list, so it can only be stale when the build phase did not run or did not
    /// write where the app reads: then a report would say almost nothing, and this says why.
    func testTheListInTheAppIsTheOneTheseSourcesMake() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../..").standardizedFileURL
        let fresh = FileManager.default.temporaryDirectory.appendingPathComponent("vocabulary-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: fresh) }
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        script.arguments = ["python3", root.appendingPathComponent("scripts/bug-report-vocabulary.py").path, fresh.path, "--force"]
        try script.run(); script.waitUntilExit()
        XCTAssertEqual(script.terminationStatus, 0)
        let made = Set(try String(contentsOf: fresh, encoding: .utf8).split(separator: "\n"))
        let bundled = Set(try String(contentsOf: try XCTUnwrap(BugReportVocabulary.file, "the app has no bug-report-vocabulary.txt"), encoding: .utf8).split(separator: "\n"))
        XCTAssertGreaterThan(made.count, 5000)
        XCTAssertLessThan(made.filter { $0.hasPrefix("w\t") }.count, 800, "words that stay anywhere are few, and written by hand")
        XCTAssertEqual(made.subtracting(bundled).sorted().prefix(20), [], "not in the app: build it again")
        XCTAssertEqual(bundled.subtracting(made).sorted().prefix(20), [], "in the app and in no source: build it again")
    }

    func testWithoutItsListTheFilterLetsNoWordThrough() {
        XCTAssertEqual(BugReportRedactor(Self.identity, vocabulary: .init(list: "")).line("session started in 12 ms"), "<word> <word> <word> 12 <word>")
    }

    func testTheAppsOwnLinesStayReadable() {
        for line in ["fleet listener bound to port 47410", "blocked on pool-2", "could not save leases.json: timed out after 30s (exit 1)", "stopped: survived SIGKILL: [4121, 4122]",
                     "check=unknown_intake intake=\(Self.issued)", "started 2026-12-15T09:00:00.123-0600, 3/5, 1.25x", "refused: claude-opus-5 effort=max", "CopperDuck12 on gemini-3.5-pro-preview, gpt-5.1-codex-max"] {
            check(line, line)
        }
    }

    /// Three faults from docs/FOLLOWUPS.md that were found in the log, each with the lines that gave it
    /// away. A filter that hides those protects nothing worth sending.
    func testTheLinesThatExplainedThreePastBugsStillDo() {
        // 2026-11-14, a prompt typed while the terminal was replaying: every look finds an empty box,
        // each time at another size, and the paste never shows.
        let replay = ["prompt session=\(Self.issued) typing stage=attempt activity=idle selected=false injector=true composer=boxEmpty(vp=2614)",
                      "prompt session=\(Self.issued) typing stage=inject=true activity=idle selected=false injector=true composer=boxEmpty(vp=411)",
                      "paste never showed in the composer; Return sent after the bound"]
        // 2026-11-13, refused by a stale soft-wrap flag: busy though it was not, and never injected. As
        // the entry says, the line did not name the gate that refused.
        let refused = ["prompt session=\(Self.issued) typing stage=inject=false activity=busy selected=false injector=true composer=boxNonEmpty(vp=3046)"]
        for line in replay + refused { check(line, line) }
        // 2026-12-12, one lost message that started two agents: the same token twice, at two stages.
        let token = "9C9C9C9C-1111-4222-8333-444455556666"
        let twice = ["neverDelivered", "failed"].map { redactor.line("lost message outcome=dispatched stage=\($0) session=\(Self.issued) token=\(token)") }
        let label = redactor.uuid(token)
        XCTAssertEqual(twice, ["neverDelivered", "failed"].map { "lost message outcome=dispatched stage=\($0) session=\(Self.issued) token=\(label)" })
    }

    func testWordsItDoesNotKnowGo() {
        check("could not open zyxomma for larkspur", "could not open <word> for <word>")
        check("error: zyxommalarkspurzyxomma, then \(String(repeating: "zq", count: 40)).", "error: <word-16+>, then <word-64+>.")
        check("held by billing.ts and src/billing/tax.ts", "held by <file>.ts and <path>.ts")
        check("na\u{EF}ve 日本語 ✅", "<word> <word> ?")
        check("LarkspurSession and TargetSession", "<word> and project-5<word>")
    }

    /// A word of the language is in a sentence of the app's, or it goes: nothing tells a client's.
    func testAnOrdinaryWordStaysInItsSentenceOnly() {
        check("paste never showed in the composer; Return sent after the bound", "paste never showed in the composer; Return sent after the bound")
        check("the composer showed a paste", "the <word> <word> a <word>")
        check("activity=idle", "activity=idle")
        check("idle", "<word>")
        // Sentences stand in one another, each with its own values.
        check("could not save leases.json: No such file or directory", "could not save leases.json: No such file or directory")
    }

    func testNamesHereAreLabelsHoweverOrdinary() {
        check("Harbor in target after 5 minutes", "account-1 in project-5 after 5 project-4")
        check("tab 0a0a0a0a-1111-4222-8333-444455556666 moved", "<word> account-1 moved")
        check("app is busy, quillon on bigbox", "project-1 is busy, <user> on host-1")
        check("zeph-9aa and ostr-4f2", "project-1-9aa and project-2-4f2")
        check("an agent was already dispatched for this session and stage within 30 minutes", "an agent was already dispatched for this session and stage within 30 project-4")
    }

    func testNumbersThatNameSomebodyGo() {
        check("12 of 4096 in 1797350000", "12 of 4096 in 1797350000")
        check("then 555-123-4567 or 4111 1111 1111 1111", "then <number> or <number>")
        check("id 493028175566901", "id <number>")
    }

    /// `app` names many a project, and the report's list of its files is about none of them.
    func testTheReportsOwnFilesKeepTheirNames() {
        check("app-log.jsonl: the oldest 3 lines were left out. app failed", "app-log.jsonl: the oldest 3 lines were left out. project-1 failed")
    }

    /// An id it did not give can be a key, and two lines about one thing must still be seen to be.
    func testAnIdTheAppDidNotGiveIsOnlyTheSameTwice() throws {
        let stranger = "9C9C9C9C-1111-4222-8333-444455556666"
        let out = redactor.line("token=\(stranger) then \(stranger.lowercased()) not \(Self.issued)")
        XCTAssertNotNil(out.range(of: #"^token=(id-[0-9a-f]{6}) then \1 not \#(Self.issued)$"#, options: .regularExpression), out)
        XCTAssertNotEqual(BugReportRedactor(Self.identity).line(stranger), redactor.line(stranger), "and not the same in another report")
    }

    /// Two turns at once, told apart.
    func testShortIdsOfRunsAndCallsAreStillToldApart() {
        let out = redactor.line("turn 3fa9c2d1-4be: teardown started; turn 77b0e4aa-c0d: teardown started; turn 3fa9c2d1-4be: teardown started; call=toolu_01AbCdEfGh")
        XCTAssertNotNil(out.range(of: #"^turn (id-[0-9a-f]{6}): teardown started; turn (?!\1)(id-[0-9a-f]{6}): teardown started; turn \1: teardown started; call=id-[0-9a-f]{6}$"#, options: .regularExpression), out)
    }

    func testPathsKeepTheirProjectDepthAndEnding() {
        check("in /Users/quillon/Clients/Ostrander/ostrander-portal/src/billing/tax.ts:12 it failed", "in project-2/…/…/….ts:12 it failed")
        check("in /Users/quillon/Library/Application Support/Flight Deck/intakes/\(Self.issued)/tape.json", "in ~/Library/Application Support/Flight Deck/intakes/\(Self.issued)/tape.json")
        check("failed at /usr/bin/git and /opt/larkspur/bin/x", "failed at /usr/bin/git and /opt/…/…/…")
        check("/reload-plugins refused", "/reload-plugins refused")
        XCTAssertEqual(redactor.place("/Users/quillon/Clients/Ostrander/ostrander-portal/My Plans/b.md"), "project-2/…/….md")
    }

    func testAFileThisBuildDoesNotKnowIsLeftOut() {
        let (data, note) = redactor.redacted(Data("{\"a\":\"b\"}".utf8), named: "later.json", until: .distantFuture)
        XCTAssertTrue(data.isEmpty)
        XCTAssertNotNil(note)
    }

    /// P10: past the deadline nothing goes out as it came in.
    func testALateFileIsDroppedAndSaysSo() {
        let line = #"{"t":"2026-12-15 09:00:00.1-0600","msg":"session started"}"# + "\n"
        for name in ["app-log.jsonl", "swarms.json", "transcript.jsonl", "intake-plan.md"] {
            let (data, note) = redactor.redacted(Data(line.utf8), named: name, until: .distantPast)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("session"), name)
            XCTAssertTrue(note?.hasPrefix(name) == true, name)
        }
    }
}
