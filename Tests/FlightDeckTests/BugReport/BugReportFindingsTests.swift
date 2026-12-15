import XCTest
@testable import FlightDeck

/// What the privacy review of 2026-12-15 got out of a report, one test for each finding. The text
/// here is prose (a plan, a conversation), where only these rules stand between it and the bundle;
/// the rest of a report also passes the vocabulary (`BugReportVocabularyTests`).
@MainActor
final class BugReportFindingsTests: XCTestCase {
    private var fixture: BugReportFixture!
    private let redactor = BugReportRedactor(BugReportRedactorTests.identity)

    override func setUp() async throws { fixture = try BugReportFixture() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: fixture.root) }

    private func assertGone(_ words: [String], from text: String, _ note: String = "", line: UInt = #line) {
        for word in words { XCTAssertFalse(text.range(of: word, options: .caseInsensitive) != nil, "\(word) is still in: \(text.prefix(400)) \(note)", line: line) }
    }
    private func prose(_ raw: String, losing words: String..., line: UInt = #line) { assertGone(words, from: redactor.text(raw), line: line) }
    private func files(_ draft: BugReportDraft = BugReportFixture.draft(), log: [String] = []) async throws -> [String: String] {
        struct Log: BugReportLogReading {
            let messages: [String]
            func read() async -> (lines: [Data], notes: [String]) {
                (messages.map { try! JSONSerialization.data(withJSONObject: ["timestamp": "2026-12-15 09:00:00.100000-0600", "category": "swarm", "messageType": "Error", "processID": 9, "eventMessage": $0]) }, [])
            }
        }
        let bundle = try await fixture.collector(log: Log(messages: log + ["ready"])).collect(draft)
        return Dictionary(uniqueKeysWithValues: try bundle.files.map { ($0.name, String(decoding: try Data(contentsOf: bundle.directory.appendingPathComponent($0.name)), as: UTF8.self)) })
    }

    // MARK: P1

    private static let github = "ghp_" + String(repeating: "a1B2", count: 9), anthropic = "sk-ant-api03-" + String(repeating: "x9Y8", count: 10)
    private static let aws = "AKIAQWERTYUIOPASDFGH", slack = "xoxb-1234567890-abcdefghijkl"

    func testP1SecretsBehindAnEscapeInsideJSONInAString() {
        for escape in [#"\n"#, #"\t"#, #"\r"#, #"\u000a"#, #"\\n"#, "%0A", "%250A"] {
            for secret in [Self.github, Self.anthropic, Self.aws, Self.slack] {
                prose(#"{"stdout":"done\#(escape)\#(secret)"}"#, losing: String(secret.suffix(16)))
                prose("done\(escape)\(secret) end", losing: String(secret.suffix(16)))
            }
            prose(#"{"stdout":"done\#(escape)DB_PASS=hunter2horse"}"#, losing: "hunter2horse")
        }
        prose("at %2FUsers%2Fmarguerite%2FDivorce%2Fplan.md", losing: "marguerite", "divorce")
        prose(#"{"a":"{\"b\":\"{\\\"password\\\":\\\"open sesame now\\\"}\"}"}"#, losing: "sesame", "open", "now")
    }

    // MARK: P2

    func testP2AccountsPoolsMachinesAndWorktreesAreLabels() async throws {
        let iso = "2026-12-15T15:00:00Z"
        let account = UUID().uuidString
        func put(_ name: String, _ object: Any) throws { try fixture.raw("state/\(name)", String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)) }
        // Each is an ordinary word, so nothing but knowing the name can tell that it is one.
        try put("swarms.json", ["swarms": [["id": BugReportFixture.swarm.uuidString, "project": BugReportFixture.subject, "poolCaps": ["orchard": 2], "banner": "pool orchard is empty",
            "agents": [["session": BugReportFixture.tab.uuidString, "lease": ["id": UUID().uuidString, "pool": "orchard", "account": ["id": account, "harness": "claude", "label": "Harbor"]]]]]]])
        try put("infra-ledger.json", ["segments": [["name": "meadow", "start": iso, "end": iso]]])
        try put("infra.json", ["machines": [] as [Any]])
        try put("delegation.json", ["runs": [["id": "r1", "host": "lantern", "state": "exited", "worktree": "\(BugReportFixture.other)-worktrees/orange", "snapshot": ["worktreeName": "orange"]]]])
        let said = "account Harbor in pool orchard ran on lantern, not on meadow, from worktree orange"
        try fixture.raw("state/intakes/\(BugReportFixture.intake.uuidString)/work/plan.md", said)
        let files = try await files(log: [said])
        for (name, text) in files { assertGone(["harbor", "orchard", "lantern", "meadow", "orange", account], from: text, name) }
        let log = try XCTUnwrap(files["app-log.jsonl"])
        XCTAssertNotNil(log.range(of: #"account account-\d in pool pool-\d ran on host-\d, not on host-\d, from worktree worktree-\d"#, options: .regularExpression), log)
        XCTAssertTrue(files["hosts.json"]?.contains("host-") == true)
    }

    // MARK: P3

    func testP3PathsAreMaskedToTheirEnd() {
        prose("open /Users/marguerite/Documents/Divorce Papers/Final \(String(repeating: "long", count: 20)) name/Custody.pdf now", losing: "divorce", "longlong", "custody")
        prose("open '/Users/marguerite/Bob's Clinic/intake \"old\"/x.pdf'", losing: "clinic", "bob", "intake", "old")
        prose("cd /Users/marguerite/Documents/Divorce Papers", losing: "divorce", "papers")
        for root in ["/opt", "/srv", "/private/tmp", "/workspace", "/root", "/var/www", "/mnt", "/Users"] { prose("in \(root)/larkspur/secretplan.ts:12 it failed", losing: "larkspur", "secretplan") }
        prose(#"C:\Users\marguerite\new clinic\tax.docx"#, losing: "marguerite", "clinic", "tax")
        prose(#"C:\\Users\\marguerite\\new clinic\\tax.docx"#, losing: "marguerite", "clinic", "tax")
        prose("see github.com/larkspur/portal/pull/7 and gitlab.com/larkspur/x", losing: "larkspur", "portal")
        prose("push larkspur-host:work/portal.git and deploy@box:portal and github.com:larkspur/portal.git", losing: "larkspur", "portal")
        for folder in [".config/larkspur", ".local/share/larkspur", ".claude/worktrees/larkspur", ".codex/larkspur", ".claude-larkspur"] {
            prose("in ~/\(folder)/larkspur.toml and /Users/quillon/\(folder)/x", losing: "larkspur")
        }
    }

    // MARK: P5

    func testP5ProjectsAreRenamedWhateverTheirNamesLookLike() {
        var who = BugReportRedactorTests.identity
        who.projects = ["minutes", "zed", "Blue Heron", "Caf\u{E9}-S\u{F8}n"].enumerated().map { .init(path: "/Users/quillon/work/\($1)", label: "project-\($0 + 2)") }
        let redactor = BugReportRedactor(who)
        for (raw, label) in ["minutes": 2, "Minutes": 2, "zed": 3, "ZED": 3, "blue_heron": 4, "BlueHeron": 4, "BLUE HERON": 4, "blue-heron": 4, "Cafe\u{301}-S\u{F8}n": 5, "caf\u{E9} s\u{F8}n": 5] {
            XCTAssertEqual(redactor.text("open \(raw) now"), "open project-\(label) now")
        }
    }

    // MARK: P6

    func testP6CloudAccountsAndProjects() {
        prose("denied arn:aws:iam::493028175566:role/larkspur-admin by policy", losing: "493028175566", "larkspur")
        prose("account 493028175566 has no quota", losing: "493028175566")
        prose("projects/larkspur-prod-281933/zones/us-east1-b", losing: "larkspur", "281933")
        prose("gcloud compute list --project larkspur-prod", losing: "larkspur")
        prose(#"{"project_id": "larkspur-prod"}"#, losing: "larkspur")
        prose("runner@larkspur-prod.iam.gserviceaccount.com", losing: "larkspur")
    }

    // MARK: P7

    func testP7CredentialsInEveryUsualForm() {
        for raw in ["curl -u bob:hunter2horse https://x.test", "mysql --password hunter2horse -h db", "gh auth --token hunter2horse", "pass=hunter2horse", "pwd: hunter2horse",
                    "passphrase: correct hunter2horse battery", "machine db.test login bob password hunter2horse", "--password='a hunter2horse b'",
                    #"password="a \"b\" hunter2horse c""#, "password: correct hunter2horse"] {
            prose(raw, losing: "hunter2horse")
        }
        let tail = String(repeating: "aB3dE6gH", count: 5)
        for prefix in ["whsec_", "hf_", "SG.", "shpat_", "gsk_", "dop_v1_", "pypi-", "lin_api_"] { prose("key \(prefix)\(tail) end", losing: String(tail.suffix(12))) }
    }

    func testP7EverythingUnderASensitiveKeyGoes() {
        let raw = #"{"credentials":{"user":"larkspur","parts":["open","sesame"]},"password":["a","hunter2horse"],"apiKey":{"v":12345678},"kept":"yes"}"#
        let out = String(decoding: redactor.file(Data((raw + "\n").utf8), named: "transcript.jsonl"), as: UTF8.self)
        assertGone(["larkspur", "sesame", "hunter2horse", "12345678"], from: out)
        XCTAssertTrue(out.contains("yes"), out)
    }

    // MARK: P8

    private static let body = (0..<12).map { n in String((0..<64).map { "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".randomCharacter($0 * 7 + n * 13) }) }

    func testP8APrivateKeyThatWasCutOrSplit() throws {
        let key = ["-----BEGIN RSA PRIVATE KEY-----"] + Self.body + ["-----END RSA PRIVATE KEY-----"]
        let middle = String(Self.body[6].prefix(30))
        prose(key.dropFirst(4).joined(separator: "\n") + "\nafter", losing: middle)
        prose(key.prefix(8).joined(separator: "\n"), losing: middle)
        prose(key.dropFirst(4).joined(separator: "\\n"), losing: middle)
        for lines in [key, Array(key.dropFirst(3)), Array(key.dropLast(3))] {
            let out = redactor.file(try JSONSerialization.data(withJSONObject: ["lines": lines, "kept": "yes"]), named: "transcript.jsonl")
            assertGone([middle], from: String(decoding: out, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/"))
        }
    }

    func testP8TheTailOfAnErrorStreamCanStartInsideAKey() async throws {
        let key = "-----BEGIN RSA PRIVATE KEY-----\n" + (Self.body + Self.body + Self.body).joined(separator: "\n") + "\n-----END RSA PRIVATE KEY-----\nexit 1"
        try fixture.raw("state/intakes/\(BugReportFixture.intake.uuidString)/runs/draft-0-drafter-0/stderr", key)
        let seats = try await files()["intake-seats.json"]
        assertGone([String(Self.body[6].prefix(20)), String(Self.body[11].prefix(20))], from: try XCTUnwrap(seats))
    }

    // MARK: P9

    func testP9NoLinkLeadsOutOfThePlanningFolder() async throws {
        let outside = fixture.root.appendingPathComponent("outside"), intake = fixture.state.appendingPathComponent("intakes/\(BugReportFixture.intake.uuidString)")
        try fixture.raw("outside/plan.md", "ESCAPED-PLAN")
        try fixture.raw("outside/run/run.json", #"{"pid":424242}"#)
        let manager = FileManager.default
        func link(_ path: String, _ target: String) throws {
            let at = intake.appendingPathComponent(path)
            try? manager.removeItem(at: at)
            try manager.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: at, withDestinationURL: outside.appendingPathComponent(target))
        }
        try link("work/plan.md", "plan.md")
        try link("runs/linked", "run")
        var files = try await files()
        XCTAssertNil(files["intake-plan.md"], "a linked file")
        XCTAssertFalse(files.values.contains { $0.contains("424242") }, "a file in a linked folder")
        try manager.removeItem(at: intake.appendingPathComponent("work"))
        try link("work", "")
        files = try await self.files()
        XCTAssertNil(files["intake-plan.md"], "a plain file in a linked folder")
        // A second name for a file outside is no link to follow, and leads out all the same.
        try manager.removeItem(at: intake.appendingPathComponent("work"))
        try manager.createDirectory(at: intake.appendingPathComponent("work"), withIntermediateDirectories: true)
        try manager.linkItem(at: outside.appendingPathComponent("plan.md"), to: intake.appendingPathComponent("work/plan.md"))
        files = try await self.files()
        XCTAssertNil(files["intake-plan.md"], "a hard link")
    }

    // MARK: P10

    func testP10ALogOfAnySizeIsDoneInTimeAndKeepsItsEnd() async throws {
        let noise = (0..<60).map { "/Users/marguerite\($0)/a b\($0)@c.d:x=\"" }.joined(separator: " ")
        var lines = (0..<60_000).map { "line \($0 % 999) \(noise.prefix(700)) \($0)" }
        lines.append("x " + String(repeating: noise, count: 4000))
        lines.append("the last line")
        let start = Date()
        let files = try await files(log: lines)
        XCTAssertLessThan(Date().timeIntervalSince(start), 40)
        let log = try XCTUnwrap(files["app-log.jsonl"])
        XCTAssertTrue(log.contains("the last line"))
        XCTAssertLessThan(log.split(separator: "\n").map(\.count).max() ?? 0, 10_000, "one line has a limit too")
        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(files["report.json"]).utf8)) as? [String: Any])
        XCTAssertTrue((report["trimmed"] as? [String])?.contains { $0.contains("app-log.jsonl") } == true, "\(report["trimmed"] ?? "")")
    }

    // MARK: P12

    func testP12APersonCalledClaudeOrMaxDoesNotRenameAModel() {
        var who = BugReportRedactorTests.identity
        who.login = "max"; who.fullName = "Claude Max Fable"
        let redactor = BugReportRedactor(who)
        XCTAssertEqual(redactor.text("ran claude-opus-5 and gpt-5.1-codex-max"), "ran claude-opus-5 and gpt-5.1-codex-max")
        let record = #"{"message":{"model":"claude-fable-5","role":"assistant"},"effort":"max","text":"ask max about it"}"# + "\n"
        let out = String(decoding: redactor.file(Data(record.utf8), named: "transcript.jsonl"), as: UTF8.self)
        XCTAssertTrue(out.contains(#""model":"claude-fable-5""#), out)
        XCTAssertTrue(out.contains(#""effort":"max""#), out)
        XCTAssertTrue(out.contains("ask <user> about it"), out)
    }

    // MARK: P13

    func testP13MoreHostEndingsAndTwoCharacterNames() {
        for ending in ["museum", "consulting", "photography", "dentist", "ventures", "nyc", "it", "pl", "in", "br", "ngo", "page", "law", "vet", "zone", "art"] {
            prose("ping larkspur.\(ending) failed", losing: "larkspur")
            prose("ping build.larkspur.\(ending):8443 failed", losing: "larkspur")
        }
        var who = BugReportRedactorTests.identity
        who.login = "bo"; who.fullName = "Bo Li"; who.machineNames = ["q7"]; who.hosts = ["zx": "host-1"]
        XCTAssertEqual(BugReportRedactor(who).text("Bo and Li on q7 and zx"), "<user> and <user> on <this-mac> and host-1")
    }

    // MARK: P14

    func testP14TimeMachineLeavesReportsAlone() throws {
        _ = try BugReportFolder.make(in: fixture.reports)
        XCTAssertEqual(try fixture.reports.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    // MARK: The end of a conversation

    /// A tab that says "working" when its agent has stopped: what its agent wrote last, and when, is
    /// the fact that settles it. Each line is in the form its agent writes.
    func testTheLastRecordsOfEveryAgentsConversationAreListedWithoutTheirWords() throws {
        let at = "2026-12-15T15:00:00Z"
        let cases: [(agent: String, line: String, expected: [String])] = [
            ("claude", #"{"type":"assistant","timestamp":"\#(at)","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"PRIVATE"},{"type":"tool_use","name":"PRIVATE"}]}}"#, ["assistant", "tool_use"]),
            ("codex", #"{"type":"event_msg","timestamp":"\#(at)","payload":{"type":"task_complete","last_agent_message":"PRIVATE"}}"#, ["event_msg", "task_complete"]),
            ("grok", #"{"timestamp":1797346800,"method":"session/update","params":{"update":{"sessionUpdate":"turn_completed","content":{"text":"PRIVATE"}}}}"#, ["turn_completed"]),
            ("gemini", #"{"type":"PLANNER_RESPONSE","created_at":"\#(at)","status":"DONE","content":"PRIVATE"}"#, ["PLANNER_RESPONSE", "DONE"]),
            ("opencode", #"{"type":"message","role":"assistant","time":1797346800000,"parts":[{"type":"reasoning","text":"PRIVATE"}]}"#, ["message", "reasoning"]),
        ]
        for (agent, line, expected) in cases {
            let old = #"{"type":"user","timestamp":"2020-01-01T00:00:00Z"}"#
            try fixture.raw("\(agent).jsonl", (Array(repeating: old, count: 30) + [line]).joined(separator: "\n") + "\n{\"half")
            let id = UUID()
            let live = try JSONSerialization.data(withJSONObject: ["tabs": [["id": id.uuidString, "agent": agent]]])
            let snapshot = BugReportSnapshot(live: live, tabs: [.init(id: id, transcript: fixture.root.appendingPathComponent("\(agent).jsonl").path)])
            let redacted = redactor.file(BugReportLiveState.completed(snapshot), named: "live-state.json")
            let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: redacted) as? [String: Any])
            let records = try XCTUnwrap((state["tabs"] as? [[String: Any]])?.first?["lastRecords"] as? [[String: Any]], agent)
            XCTAssertEqual(records.count, 20)
            let last = try XCTUnwrap(records.last)
            XCTAssertEqual((last["at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }, ISO8601DateFormatter().date(from: at), agent)
            let said = String(decoding: redacted, as: UTF8.self)
            for word in expected { XCTAssertTrue("\(last)".contains(word), "\(agent): \(last)") }
            XCTAssertFalse(said.contains("PRIVATE"))
        }
    }
}

private extension String {
    func randomCharacter(_ n: Int) -> Character { self[index(startIndex, offsetBy: n % count)] }
}
