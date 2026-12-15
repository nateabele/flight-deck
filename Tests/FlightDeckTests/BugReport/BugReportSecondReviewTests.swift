import XCTest
@testable import FlightDeck

/// What the second privacy review (2026-12-15) got out of a report, a test for each finding.
@MainActor
final class BugReportSecondReviewTests: XCTestCase {
    private var fixture: BugReportFixture!
    private let redactor = BugReportRedactor(BugReportRedactorTests.identity)

    override func setUp() async throws { fixture = try BugReportFixture() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: fixture.root) }

    private func assertGone(_ words: [String], from text: String, _ note: String = "", line: UInt = #line) {
        for word in words where text.range(of: word, options: .caseInsensitive) != nil { XCTFail("\(word) is still in: \(text.prefix(300)) \(note)", line: line) }
    }
    private func redactor(_ change: (inout BugReportRedactor.Identity) -> Void) -> BugReportRedactor {
        var who = BugReportRedactorTests.identity
        change(&who)
        return BugReportRedactor(who)
    }
    private func files(log: [String] = ["ready"]) async throws -> [String: String] {
        struct Log: BugReportLogReading {
            let messages: [String]
            func read() async -> (lines: [Data], notes: [String]) {
                (messages.map { try! JSONSerialization.data(withJSONObject: ["timestamp": "2026-12-15 09:00:00.100000-0600", "category": "swarm", "messageType": "Error", "processID": 9, "eventMessage": $0]) }, [])
            }
        }
        let bundle = try await fixture.collector(log: Log(messages: log)).collect(BugReportFixture.draft())
        return Dictionary(uniqueKeysWithValues: try bundle.files.map { ($0.name, String(decoding: try Data(contentsOf: bundle.directory.appendingPathComponent($0.name)), as: UTF8.self)) })
    }

    // MARK: N1

    private static let tail = String(repeating: "aB3dE6gH", count: 5)
    /// Each secret of the first review, and what of it must be gone.
    private static let secrets: [(text: String, words: [String])] = [
        ("ghp_\(String(repeating: "a1B2", count: 9))", ["a1B2a1B2"]), ("sk-ant-api03-\(String(repeating: "x9Y8", count: 10))", ["x9Y8x9Y8"]),
        ("AKIAQWERTYUIOPASDFGH", ["QWERTYUIOP"]), ("xoxb-1234567890-abcdefghijkl", ["abcdefghijkl"]), ("password: hunter2horse", ["hunter2horse"]), ("DB_PASS=hunter2horse", ["hunter2horse"]),
        ("--token hunter2horse", ["hunter2horse"]), ("curl -u bob:hunter2horse", ["hunter2horse"]), ("/Users/marguerite/Divorce/plan.md", ["marguerite", "divorce"]),
        ("marguerite@larkspur.org", ["marguerite", "larkspur"]), ("https://bob:hunter2horse@larkspur.com/x", ["hunter2horse", "larkspur"]), ("git@github.com:larkspur/x.git", ["larkspur"]),
        ("larkspur-host.museum", ["larkspur"]), ("arn:aws:iam::493028175566:role/larkspur", ["493028175566", "larkspur"]), ("Quillon Vantresca", ["quillon", "vantresca"]),
        ("ostrander-portal", ["ostrander"]), ("10.98.76.54", ["10.98.76"]), ("whsec_\(tail)", [tail]), ("hf_\(tail)", [tail]), ("SG.\(tail)", [tail]), ("shpat_\(tail)", [tail]),
        ("gsk_\(tail)", [tail]), ("dop_v1_\(tail)", [tail]), ("pypi-\(tail)", [tail]), ("lin_api_\(tail)", [tail]),
    ]

    func testN1AColourBeforeASecretDoesNotHideIt() {
        let escapes = ["\u{1B}", #"\u001b"#, #"\u001B"#, #"\x1b"#, #"\033"#, #"\e"#, #"\\u001b"#, "%1B", "^["]
        for (secret, words) in Self.secrets {
            for esc in escapes {
                for (before, after) in [("\(esc)[32m", "\(esc)[0m"), ("\(esc)[1;38;5;208m", "\(esc)[m"), ("done\(esc)[2K\(esc)[1G", "\(esc)[K"), ("ok\(esc)[31m", "")] {
                    let raw = "x \(before)\(secret)\(after)"
                    assertGone(words, from: redactor.text(raw), "prose \(raw.debugDescription)")
                    assertGone(words, from: redactor.line(raw), "closed \(raw.debugDescription)")
                }
            }
            // Only what is left when something has already taken the escape character out.
            assertGone(words, from: redactor.text("x [32m\(secret)[0m"), "bare")
            assertGone(words, from: redactor.text("\u{9B}32m\(secret)"), "C1")
            assertGone(words, from: String(decoding: redactor.file(try! JSONSerialization.data(withJSONObject: ["out": "ok\u{1B}[32m\(secret)\u{1B}[0m"]), named: "transcript.jsonl"), as: UTF8.self), "json")
        }
        // A match that `grep` coloured stands in the middle of the key.
        let key = "ghp_\(String(repeating: "a1B2", count: 9))", split = key.index(key.startIndex, offsetBy: 20)
        assertGone(["a1B2a1B2"], from: redactor.text("\(key[..<split])\u{1B}[31m\(key[split...])"))
        assertGone(["marguerite"], from: redactor.text("in /Users/\u{1B}[1mmarguerite\u{1B}[0m/x.md"))
    }

    func testN1LinksAndTitlesInATerminalGoWhole() {
        for (esc, end) in [("\u{1B}", "\u{07}"), ("\u{1B}", "\u{1B}\\"), (#"\u001b"#, #"\u0007"#), (#"\x1b"#, #"\x07"#), (#"\033"#, #"\033\\"#)] {
            let raw = "a \(esc)]8;;https://larkspur.com/x\(end)link\(esc)]8;;\(end) \(esc)]0;marguerite: ~/divorce\(end)b"
            assertGone(["larkspur", "marguerite", "divorce", "]8;", "]0;"], from: redactor.text(raw), raw.debugDescription)
        }
        XCTAssertEqual(redactor.text("\u{1B}[1mBuild\u{1B}[0m the [32] thing"), "Build the [32] thing")
    }

    // MARK: N2

    /// The planning agent's whole output is the project's sentences and code, made of ordinary words.
    private static let client = "The dental clinic in Miami must approve the grace period before the harbor launch. let price = office.total * 3"

    func testN2WhatAnAgentPrintedIsOnlyCountedUnlessItIsAKnownError() async throws {
        let base = "state/intakes/\(BugReportFixture.intake.uuidString)"
        func put(_ name: String, _ object: Any) throws { try fixture.raw("\(base)/\(name)", String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)) }
        let error = "\(Self.client)\nAPI Error: 529 Overloaded\n\(Self.client)"
        try put("intake.json", ["id": BugReportFixture.intake.uuidString, "projectPath": BugReportFixture.subject, "state": "failed", "failure": "Claude exited 1: \(Self.client)", "rawFailureOutput": Self.client])
        try put("tape.json", ["status": "failed", "pauseDiagnosis": ["category": "harnessError", "detail": error, "action": "Retry the round."],
                              "checkpoints": [["id": 1, "record": ["note": "n", "slots": [["role": "drafter", "diagnosis": ["category": "harnessError", "detail": Self.client]]]]]]])
        try fixture.raw("\(base)/runs/draft-0-drafter-0/stderr", error)
        try fixture.raw("\(base)/runs/draft-0-drafter-0/stdout", String(decoding: try JSONSerialization.data(withJSONObject: ["type": "result", "is_error": true, "result": error, "error": Self.client]), as: UTF8.self) + "\n")
        let files = try await files()
        let words = ["dental", "clinic", "miami", "approve", "grace", "period", "harbor", "launch", "office", "price", "total"]
        for name in ["intake.json", "intake-rounds.json", "intake-seats.json"] { assertGone(words, from: try XCTUnwrap(files[name]), name) }
        for name in ["intake-rounds.json", "intake-seats.json"] { XCTAssertTrue(files[name]?.contains("API Error: 529 Overloaded") == true, "\(name) lost the fact that diagnoses") }
        let intake = try XCTUnwrap(files["intake.json"])
        XCTAssertTrue(intake.contains("exited 1"), intake)
        XCTAssertTrue(intake.contains("<\(Self.client.count) characters>"), intake)
    }

    // MARK: N3

    func testN3NoLineIsSlowHoweverLongOrHostile() {
        let size = 80_000
        func full(_ unit: String) -> String { String(repeating: unit, count: size / unit.count) }
        let hostile = [full("a") + "=", full("aB") + ":", full("a_") + "=", full("a-"), full("a."), full("a.b@") + "x", full("a") + "@", "x:" + full("a/"), full("a ") + "=", "password=" + full(" "), full("\"/a"),
                       full("/a"), full("{\""), full("[["), full("eyJ"), full("%41"), full(#"\\\\"#), full("\u{1B}["), full("\u{1B}]"), full("1 234 "), full("A1b2C3"), full("token "), full("-----END PRIVATE KEY-----")]
        for raw in hostile {
            for (kind, body) in [("prose", { self.redactor.text(raw) }), ("closed", { self.redactor.line(raw) })] as [(String, () -> String)] {
                let start = Date()
                _ = body()
                XCTAssertLessThan(Date().timeIntervalSince(start), 4, "\(kind) \(raw.prefix(12).debugDescription)")
            }
        }
    }

    func testN3TheDeadlineHoldsInsideOneLineToo() {
        let line = (0..<520).map { "word\($0) /Users/a\($0)/b x@y\($0).org" }.joined(separator: " ")
        let start = Date()
        let (_, note) = redactor.redacted(Data(Array(repeating: line, count: 40).joined(separator: "\n").utf8), named: "intake-plan.md", until: start + 0.01)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertNotNil(note)
        // A line no one writes by hand: its length is what is said of it.
        let long = String(repeating: "plain words ", count: 5000)
        XCTAssertEqual(redactor.text("a\n\(long)\nb"), "a\n<\(long.count) characters>\nb")
    }

    // MARK: N4

    func testN4OrdinaryWordsAloneSayNothing() {
        assertGone(["dental", "clinic", "miami", "grace", "period", "harbor", "attorney", "wolf", "office", "approve", "launch"], from: redactor.line("The dental clinic in Miami: attorney Grace Wolf must approve the harbor office launch"))
        let words = (try? String(contentsOfFile: BugReportVocabulary.file?.path ?? "", encoding: .utf8)) ?? ""
        XCTAssertFalse(words.isEmpty)
        for word in ["attorney", "dental", "miami", "harbor", "wolf", "lawyer", "florist"] {
            XCTAssertNil(words.range(of: "(?m)^\\w\\t\(word)$", options: .regularExpression), "\(word) is a word of the vocabulary")
        }
        // An enum has a case of this name: it stays as a field's value, and nowhere else.
        XCTAssertEqual(redactor.line("activity=grace, grace"), "activity=grace, <word>")
    }

    /// A field with one word in it holds a value, as `activity=idle` does in a line, and the report is
    /// little use without it. Names come first there too.
    func testN4AFieldsOnlyWordIsJudgedAsAValue() throws {
        func cut(_ text: String) throws -> String? { (BugReportShape.fields(["health": .text]).cut(["health": text], by: redactor) as? [String: Any])?["health"] as? String }
        XCTAssertEqual(try cut("idle"), "idle")
        XCTAssertEqual(try cut("dental"), "<word>")
        XCTAssertEqual(try cut("idle dental"), "<word> <word>")
        // An enum written on one line has its cases in the list as any other has.
        XCTAssertEqual(redactor.code("blocks"), "blocks")
        XCTAssertEqual(redactor.code("parent-child"), "parent-child")
    }

    func testN4AgentsNamesAreKnownOnlyWhole() {
        XCTAssertEqual(redactor.line("released lane=main (SunnyShore) by hand"), "released lane=main (SunnyShore) by hand")
        assertGone(["sunny", "shore", "willow"], from: redactor.line("released Sunny to Shore and WillowBank by hand"))
    }

    // MARK: N5

    func testN5PartsOfKnownNames() {
        let redactor = redactor {
            $0.accounts = [.init(id: UUID().uuidString, label: "account-1", names: ["Larkspur Dental, Inc.", "marguerite.finch@pellingham.example"])]
            $0.projects.append(.init(path: "/Users/quillon/Clients/Bellweather Trust/intake-app", label: "project-5"))
        }
        for text in ["call Larkspur Dental about it", "LarkspurDental", "ask marguerite.finch", "the Pellingham site", "for Bellweather Trust", "bellweather_trust"] {
            for out in [redactor.text(text), redactor.line(text)] { assertGone(["larkspur", "dental", "marguerite", "finch", "pellingham", "bellweather"], from: out) }
        }
    }

    // MARK: N6

    func testN6ANeedIsCountedInTheLogNotQuoted() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Sources/FlightDeck/FlightControl/Swarm/SwarmController.swift").standardizedFileURL
        for line in try String(contentsOf: source, encoding: .utf8).split(separator: "\n") where line.contains("could not file the need") {
            XCTAssertFalse(line.contains(#"\(signal.what)"#), String(line))
        }
    }

    // MARK: The leftovers

    func testNamesAreLookedForBeforeAnyException() throws {
        let redactor = redactor {
            $0.projects = [.init(path: "/Users/quillon/x/app", label: "project-1", isSubject: true), .init(path: "/Users/quillon/x/status", label: "project-2"),
                           .init(path: "/Users/quillon/x/idle", label: "project-3"), .init(path: "/Users/quillon/x/work", label: "project-4"), .init(path: "/Users/quillon/x/sessions", label: "project-5")]
            $0.pools = ["claude-max": "pool-1"]
            $0.accounts = [.init(id: UUID().uuidString, label: "account-1", names: ["App"])]
        }
        let record = #"{"idle":1,"nested":{"work":"x"},"kind":"work","type":"idle","state":"work","status":"idle","pool":"claude-max","model":"claude-max"}"#
        let out = String(decoding: redactor.file(Data((record + "\n").utf8), named: "transcript.jsonl"), as: UTF8.self)
        assertGone(["idle", "work", "claude-max"], from: out)
        for text in [redactor.text("pool claude-max, open App, a WorkItem in work2 and myWork"), redactor.line("pool claude-max, open App, a WorkItem in work2 and myWork")] {
            assertGone(["claude-max", "work"], from: text)
            XCTAssertNil(text.range(of: #"\bapp\b"#, options: [.regularExpression, .caseInsensitive]), text)
            XCTAssertTrue(text.contains("network") || !text.contains("net"), text)
        }
        XCTAssertEqual(redactor.text("the network is up"), "the network is up", "`work` inside a longer word that is none of its own")
        assertGone(["sessions"], from: redactor.text("https://api.anthropic.com/v1/code/sessions"))
    }

    func testThePlacesAndKeysProseStillLetThrough() {
        let key = String(repeating: "aB3dE6gH", count: 5)
        let cases: [(String, [String])] = [
            ("gh repo clone larkspur/portal", ["larkspur", "portal"]), ("gh repo view larkspur/portal --web", ["larkspur"]), ("gh pr list -R larkspur/portal", ["larkspur"]), ("--repo larkspur/portal", ["larkspur"]),
            ("see api.github.com/repos/larkspur/portal/pulls", ["larkspur", "portal"]), ("deployed in project larkspur-prod", ["larkspur"]), ("in project \"larkspur-prod-281\" now", ["larkspur"]),
            ("key sbp_\(key)", [key]), ("key dckr_pat_\(key)", [key]), ("key AGE-SECRET-KEY-1\(key.uppercased())", [key.uppercased()]),
            ("ping larkspur.no and larkspur.me and larkspur.app and larkspur.sh", ["larkspur"]),
        ]
        for (raw, words) in cases { assertGone(words, from: redactor.text(raw)); assertGone(words, from: redactor.line(raw)) }
        for kept in ["run build.sh", "open Flight Deck.app", "call self.me", "in project settings"] { XCTAssertEqual(redactor.text(kept), kept) }
    }

    // MARK: What the sheet says

    func testWhatTheSheetSaysOfEachFileIsTrue() async throws {
        let bundle = try await fixture.collector().collect(BugReportFixture.draft())
        let why = Dictionary(uniqueKeysWithValues: bundle.files.map { ($0.name, $0.why) })
        XCTAssertTrue(why["report.json"]?.contains("model") == true && why["report.json"]?.contains("memory") == true, why["report.json"] ?? "")
        XCTAssertTrue(why["intake.json"]?.contains("what the planning agent printed are only counted") == true, why["intake.json"] ?? "")
        XCTAssertTrue(why["intake-seats.json"]?.contains("What it printed is only counted") == true, why["intake-seats.json"] ?? "")
        XCTAssertTrue(why["hosts.json"]?.contains("a number in place of each name") == true, why["hosts.json"] ?? "")
        XCTAssertFalse(why["intake-plan.md"]?.contains("as it stands") == true, why["intake-plan.md"] ?? "")
    }
}
