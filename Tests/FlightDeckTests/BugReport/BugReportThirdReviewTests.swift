import IntakeKit
import XCTest
@testable import FlightDeck

/// What the third privacy review (2026-12-15) got out of a report, a test for each finding.
@MainActor
final class BugReportThirdReviewTests: XCTestCase {
    private var fixture: BugReportFixture!
    private let redactor = BugReportRedactor(BugReportRedactorTests.identity)

    override func setUp() async throws { fixture = try BugReportFixture() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: fixture.root) }

    private func assertGone(_ words: [String], from text: String, _ note: String = "", line: UInt = #line) {
        for word in words where text.range(of: word, options: .caseInsensitive) != nil { XCTFail("\(word) is still in: \(text.prefix(300).debugDescription) \(note)", line: line) }
    }
    private func cut(_ shape: BugReportShape, _ text: String) -> String { shape.cut(text, by: redactor) as? String ?? "" }

    // MARK: L1

    /// Of words that stay wherever they stand, so only leaving the title out helps.
    private static let title = "Missing user token on server"

    func testL1AReasonNamesItsTaskByIDOnly() {
        for why in [TaskWhy.waitingOnTask(id: "zeph-1aa", title: Self.title), .waitingOnGate(id: "zeph-1aa", title: Self.title)] {
            let said = BugReportSnapshot.reason(why)
            assertGone([Self.title], from: said)
            XCTAssertTrue(said.contains("waiting on") && said.contains("zeph-1aa"), said)
        }
        XCTAssertEqual(BugReportSnapshot.reason(.starting), TaskWhy.starting.line)
    }

    func testL1AQuotedTitleIsItsLength() async throws {
        let odd = "Missing \u{201D} token", file = "state/intakes/\(BugReportFixture.intake.uuidString)/intake.json"
        let warnings = [Self.title, odd].flatMap { ["Task \u{201C}\($0)\u{201D} no longer cites visual-ab: the visual was removed", "Task \u{201C}\($0)\u{201D} no longer cites x: the plan's architecture block has no such entry"] }
        let record: [String: Any] = ["id": BugReportFixture.intake.uuidString, "projectPath": BugReportFixture.subject, "state": "failed", "failure": "Could not write triage inputs: \u{201C}\(Self.title)\u{201D}",
                                     "release": ["warnings": warnings, "error": "\u{201C}\(Self.title)\u{201D}: No such file or directory"]]
        try fixture.raw(file, String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self))
        let bundle = try await fixture.collector().collect(BugReportFixture.draft())
        let intake = String(decoding: try Data(contentsOf: bundle.directory.appendingPathComponent("intake.json")), as: UTF8.self)
        assertGone(["user token", "Missing"], from: intake)
        for kept in ["<\(Self.title.count) characters>", "no longer cites", "the visual was removed", "No such file or directory", "Could not write triage inputs"] { XCTAssertTrue(intake.contains(kept), "\(kept): \(intake)") }
    }

    // MARK: L2

    func testL2APersonsNameIsNoValueOfAField() throws {
        let intake = try XCTUnwrap(BugReportShape.liveState.cut(["intake": ["tasks": ["mark", "grace", "dom", "ruby", "claude", "CopperDuck"].map { ["id": "zeph-1aa", "assignee": $0] }]], by: redactor) as? [String: Any])
        let shown = ((intake["intake"] as? [String: Any])?["tasks"] as? [[String: Any]] ?? []).compactMap { $0["assignee"] as? String }
        XCTAssertEqual(shown.count, 6)
        for name in shown.dropLast() { XCTAssertNotNil(name.range(of: "^id-[0-9a-f]{6}$", options: .regularExpression), name) }
        XCTAssertEqual(shown.last, "CopperDuck")
        for name in ["mark", "grace", "idle", "ruby"] {
            XCTAssertEqual(cut(.text, name), "<word>", "a field of free text")
            let tabs = BugReportShape.savedTabs.cut(["sessions": [["flywheelAgentName": name]]], by: redactor)
            assertGone([name], from: String(describing: tabs))
        }
        XCTAssertEqual(cut(.code, "idle"), "idle")
        // A project can name kinds of its own.
        let ops = String(describing: BugReportShape.intake.cut(["changeSet": ["ops": [["taskKind": "implement-simple"], ["taskKind": "grace"]]]], by: redactor))
        XCTAssertTrue(ops.contains("implement-simple"), ops)
        assertGone(["grace"], from: ops)
    }

    func testL2TheAppsOwnStatesStayAsTheyAre() throws {
        for health in ["live", "unknown", "stalled: silent for 30 minutes"] {
            let live: [String: Any] = ["tabs": [["composer": "live", "moving": "account"]], "swarms": [["agents": [["health": health]]]]]
            XCTAssertEqual(BugReportShape.liveState.cut(live, by: redactor) as? NSDictionary, live as NSDictionary)
        }
    }

    // MARK: L3

    private static let key = "ghp_" + String(repeating: "a1B2", count: 9)

    func testL3AKeyOfAnObjectIsReadForSecrets() {
        for secret in [Self.key, "AKIAQWERTYUIOPASDFGH", "sk_live_" + String(repeating: "a1B2", count: 6)] {
            assertGone([secret], from: String(describing: redactor.json([secret: 1])))
            assertGone([secret], from: redactor.text("{\"\(secret)\": 1}"))
        }
        XCTAssertEqual(redactor.json(["max_tokens": 5]) as? [String: Int], ["max_tokens": 5])
    }

    func testL3EveryCodeOfATerminalGoes() {
        let codes = ["\u{1B}[2J", "\u{1B}[A", "\u{1B}[1;5f", "\u{1B}[s", "\u{1B}[6n", "\u{1B}[?25l", "\u{1B}7", "\u{1B}M", "\u{1B}=", "\u{1B}c", "\\x9b32m", "\\x9bK", "\\0337", "\\x1b8", "\\x1b[3P", "\\u001bM", "\u{9B}5n"]
        for code in codes {
            for secret in [Self.key, "AKIAQWERTYUIOPASDFGH"] {
                for text in ["x \(code)\(secret)", "\(code)\(secret)\(code)"] { assertGone([secret, String(secret.dropFirst()), String(secret.dropLast(2))], from: redactor.text(text), text.debugDescription) }
            }
            assertGone(["marguerite"], from: redactor.text("\(code)/Users/marguerite/x.md"), code.debugDescription)
        }
        // Half of a code, where a text was cut to its end, and what a letter after `[` is when the key is it.
        for half in ["[32m", "32m", "2m", ";1m", "m", "[K", "1K"] { assertGone([Self.key], from: redactor.text(half + Self.key), half) }
        assertGone([Self.key], from: redactor.text("\u{1B}[" + Self.key))
        XCTAssertEqual(redactor.text("12 seconds, 5m each"), "12 seconds, 5m each")
        XCTAssertEqual(redactor.text("[Kept] as [32] was"), "[Kept] as [32] was")
    }

    func testL3NothingBetweenItsLettersHidesAKey() {
        for mark in ["\u{2009}", "\u{202F}", "\u{0301}", "\u{0336}", "&#8203;", "&#x200B;", "&zwnj;", "\\ud800", "\\u200b", "\\u0301", "\u{FFFD}", "\u{200B}"] {
            for at in [2, 4, 12] {
                var text = Self.key
                text.insert(contentsOf: mark, at: text.index(text.startIndex, offsetBy: at))
                let out = redactor.text("key is \(text) here")
                assertGone([String(Self.key.suffix(16))], from: out, "\(mark.debugDescription) at \(at)")
            }
            assertGone([String(Self.key.suffix(12))], from: redactor.text(Self.key.map(String.init).joined(separator: mark)), mark.debugDescription)
        }
        XCTAssertEqual(redactor.text("12\u{2009}000 caf\u{E9}s &amp; bars"), "12 000 caf\u{E9}s &amp; bars")
    }

    // MARK: L4

    func testL4AMarkerWrittenOutIsNotTrusted() {
        for (open, close) in [(#""#, #""#), (#"\\uE000"#, #"\\uE001"#), ("%EE%80%80", "%EE%80%81"), (#""#, #""#), ("\u{E000}", "\u{E001}")] {
            for text in ["\(open)Quillon Vantresca\(close)", "\(open)dental \(Self.key)\(close)"] {
                assertGone(["Quillon", Self.key], from: redactor.text(text), open)
                assertGone(["Quillon", "dental", Self.key], from: redactor.line(text), open)
            }
            assertGone(["Quillon"], from: String(describing: redactor.json(["a": "{\"b\":\"\(open)Quillon\(close)\"}"])), open)
        }
    }

    // MARK: Usefulness

    /// Every sentence `IntakeService` fails with, what is filled in left out of what must come through.
    private static let failures: [(said: String, kept: String)] = [
        ("No model is available to run planning rounds.", "No model is available to run planning rounds"),
        ("Could not queue the first planning round: dental", "Could not queue the first planning round"),
        ("Could not queue the command for the planning runner: dental", "Could not queue the command for the planning runner"),
        ("Planning rounds reached review, but no checkpoint has a readable change set and graph to release.", "no checkpoint has a readable change set and graph to release"),
        ("Could not record the planning rounds' graph for release review: dental", "Could not record the planning rounds' graph for release review"),
        ("Send Back didn't finish. Your review is as you left it \u{2014} send the tasks back again, or release.", "Your review is as you left it"),
        ("This build cannot run planning rounds (no runner).", "This build cannot run planning rounds (no runner"),
        ("Could not start the planning runner: this build has no bundled flightdeck CLI", "this build has no bundled flightdeck CLI"),
        ("Could not start the planning runner: this build has no usable fd-abduco", "this build has no usable fd-abduco"),
        ("Could not read the task graph before release: dental", "Could not read the task graph before release"),
        ("The triage-time graph for this change set is missing or no longer validates; retry triage.", "The triage-time graph for this change set is missing or no longer validates; retry triage"),
        ("The change set no longer validates: a dependency names a new task the plan never creates", "a dependency names a new task the plan never creates"),
        ("Drift changed since review; confirm or drop the drifted ops again.", "Drift changed since review; confirm or drop the drifted ops again"),
        ("The change set no longer validates against the live graph: two new tasks were given the same name", "two new tasks were given the same name"),
        ("The change set could not be reconciled with the live graph.", "The change set could not be reconciled with the live graph"),
        ("Could not read the task graph: dental", "Could not read the task graph"),
        ("Could not write triage inputs: dental", "Could not write triage inputs"),
        ("The corrected reply carried no change set.", "The corrected reply carried no change set"),
        ("The change set failed validation twice: a task was made to depend on itself", "a task was made to depend on itself"),
        ("Asked to encode at Bead fidelity, but the reply carried no change set.", "fidelity, but the reply carried no change set"),
        ("Flight Deck quit during release; some tasks may already be written \u{2014} check `br list` before retrying.", "Flight Deck quit during release; some tasks may already be written"),
        ("Flight Deck quit while triage was running.", "Flight Deck quit while triage was running"),
        ("Could not run triage: dental", "Could not run triage"),
        ("Could not run Claude: dental", "Could not run"),
        ("Claude exited 1: dental", "exited 1"),
        ("Triage did not return the expected JSON: dental", "Triage did not return the expected JSON"),
        ("docs/plans/ has changes that are not committed. Commit or remove them, then release again; nothing was written.", "has changes that are not committed. Commit or remove them, then release again; nothing was written"),
        ("git commit failed while exporting the plan: dental", "failed while exporting the plan"),
        ("The plan export has an unsafe path (dental); nothing was written.", "The plan export has an unsafe path"),
    ]

    func testEveryPlanningFailureSaysWhatItIs() {
        for failure in Self.failures {
            let out = redactor.error(failure.said)
            XCTAssertTrue(out.contains(failure.kept), "\(failure.said) became \(out)")
            assertGone(["dental"], from: out)
        }
    }

    // MARK: Sentences

    func testWhatIsSaidOfTheFilesIsTrue() async throws {
        let bundle = try await fixture.collector().collect(BugReportFixture.draft())
        let why = Dictionary(uniqueKeysWithValues: bundle.files.map { ($0.name, $0.why) })
        XCTAssertNotNil(why["intake-runs.json"])
        XCTAssertNil(why["intake-seats.json"])
        XCTAssertTrue(why["intake-rounds.json"]?.contains("the private details Flight Deck recognizes") == true, why["intake-rounds.json"] ?? "")
        let report = String(decoding: try Data(contentsOf: bundle.directory.appendingPathComponent("report.json")), as: UTF8.self)
        XCTAssertTrue(report.contains("except for errors known beforehand"), report)
        // A title and a description can hold a name like any other text of a person's.
        let alone = try await fixture.collector().collect(BugReportFixture.draft(intake: false))
        XCTAssertEqual(BugReportWords.namesStay(alone.files.compactMap(\.quotes)), "Names or private details inside your title and description may remain, because Flight Deck removes only those it recognizes.")
    }
}
