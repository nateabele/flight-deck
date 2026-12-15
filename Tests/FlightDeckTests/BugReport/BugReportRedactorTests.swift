import XCTest
@testable import FlightDeck

final class BugReportRedactorTests: XCTestCase {
    static let identity = BugReportRedactor.Identity(
        home: "/Users/quillon", login: "quillon", fullName: "Quillon Vantresca",
        machineNames: ["Quillons-Laptop", "Quillon’s Laptop"], hosts: ["bigbox": "host-1"],
        projects: [
            .init(path: "/Users/quillon/Clients/Zephyrine/app", label: "project-1", isSubject: true, taskPrefixes: ["zeph"]),
            .init(path: "/Users/quillon/Clients/Ostrander/ostrander-portal", label: "project-2", taskPrefixes: ["ostr"]),
            .init(path: "/Users/quillon/claude", label: "project-3"),
            .init(path: "/Users/quillon/minutes", label: "project-4"),
        ])
    private let redactor = BugReportRedactor(identity)

    private func check(_ raw: String, _ expected: String, line: UInt = #line) {
        XCTAssertEqual(redactor.text(raw), expected, line: line)
    }

    func testSecretsGo() {
        check("key sk-ant-api03-\(String(repeating: "a", count: 40)) end", "key [redacted] end")
        check("slack xoxb-1234567890-abcdefghij end", "slack [redacted] end")
        check("google AIza\(String(repeating: "b", count: 35)) end", "google [redacted] end")
        check("password=hunter2 next", "password=[redacted]") // a passphrase has spaces
        check("Authorization: Basic cXVpbGxvbjpwdw== next", "Authorization: Basic [redacted] next")
        check("a\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\nBBBB\n-----END OPENSSH PRIVATE KEY-----\nb", "a\n[redacted key]\nb")
        // A key cut off by a length cap has no END line.
        check("a -----BEGIN PRIVATE KEY-----\nAAAA\nBBBB", "a [redacted key]")
    }

    func testEnvironmentValuesGoAndNamesStay() {
        check("DATABASE_URL=postgres://u:p@db/x STRIPE=abc ok", "DATABASE_URL=[removed] STRIPE=[removed] ok")
        check(#"export GREETING="hello there" done"#, "export GREETING=[removed] done")
    }

    func testURLsLoseLoginsQueriesAndPrivateHosts() {
        check("https://bob:pw@api.github.com/repos/acme/x?token=abc", "https://api.github.com/…")
        check("https://api.anthropic.com/v1/code/sessions?limit=100#frag", "https://api.anthropic.com/v1/code/sessions")
        check("see https://wiki.ostrander.example/secret/page now", "see https://<host>/… now")
        check("http://127.0.0.1:8080/health?x=1", "http://127.0.0.1:8080/health")
        check("git@github.com:ostrander/portal.git", "<git-remote>")
    }

    func testAddressesAndHostNamesGo() {
        check("mail q.v+x@example.com now", "mail <email> now")
        check("at 10.11.12.13:47410 and fe80::1ff:fe23:4567:890a end", "at <ip>:47410 and <ip> end")
        // `tailscale status`: a relative's login with its domain cut off, beside their phone's name.
        check("100.64.1.2    maras-iphone  mara.vantresca@  iOS", "<ip>    <host>  <email>  iOS")
        check("loopback 127.0.0.1 stays, so does 10:09:01 and std::vector", "loopback 127.0.0.1 stays, so does 10:09:01 and std::vector")
        check("mac a4:83:e7:01:02:03 end", "mac <mac-address> end")
        check("on Quillons-Laptop.local and bigbox and devbox.tail1234.ts.net", "on <this-mac> and host-1 and <host>")
        check("zone riverside.school, app acme.vercel.app", "zone <host>, app <host>")
        check("*.riverside.school _dmarc.riverside.school ./pilot.riverside.school", "*.<host> _<host> ./<host>")
        check("SessionStore.swift settings.local.json Flight Deck.app stay", "SessionStore.swift settings.local.json Flight Deck.app stay")
    }

    func testPathsBecomeTildeAndLabels() {
        check("/Users/quillon/Clients/Zephyrine/app/Sources/Main.swift", "project-1/Sources/Main.swift")
        check("/Users/quillon/Clients/Ostrander/ostrander-portal/src/billing/tax.ts:12", "project-2/…/…/….ts:12")
        check("/Users/quillon/Documents/Divorce Papers/plan.md", "~/…/…/….md")
        check("/Users/someoneelse/Secret Stuff/x", "~/…/…")
        check("/Volumes/Ostrander Backup/x.zip", "/Volumes/…/….zip")
        check("/Users/quillon/Library/Application Support/Flight Deck/swarms.json", "~/Library/Application Support/Flight Deck/swarms.json")
        check("/Users/quillon/.claude/projects/-Users-quillon-Clients-Ostrander-ostrander-portal/a.jsonl",
              "~/.claude/projects/…/….jsonl")
        check(#"{\"p\":\"\/Users\/quillon\/Clients\/Zephyrine\/app\"}"#, ##"{"p":"project-1"}"##)
    }

    func testPeopleAndOtherProjectsAreNotNamed() {
        check("Quillon Vantresca (quillon, quillonvantresca, qvantresca) wrote", "<user> (<user>, <user>, <user>) wrote")
        check("cc mara vantresca", "cc mara <user>")
        check("Ostrander-Portal task ostr-4f2 blocks zeph-9aa", "project-2 task project-2-4f2 blocks zeph-9aa")
        check("within 30 minutes, in ~/minutes or /Users/quillon/minutes", "within 30 project-4, in project-4 or project-4")
        check("claude started", "claude started") // a project folder named for an agent must not rename the agent
    }

    func testJSONKeepsItsShape() throws {
        let raw = #"{"password":"hunter2","note":"token=abc\"} tail","n":3,"env":{"AWS_PROFILE":"corp","X":"1"},"on":true,"/Users/quillon/z|t":null}"#
        let out = redactor.file(Data(raw.utf8), named: "transcript.jsonl")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: out) as? [String: Any])
        XCTAssertEqual(object["password"] as? String, "[redacted]")
        XCTAssertEqual(object["env"] as? [String], ["AWS_PROFILE", "X"])
        XCTAssertEqual(object["n"] as? Int, 3)
        XCTAssertEqual(object["on"] as? Bool, true)
        XCTAssertFalse(String(decoding: out, as: UTF8.self).contains("quillon"))
    }

    func testJSONLinesThatDoNotParseAreDropped() {
        let out = redactor.file(Data("{\"a\":1}\n{\"a\":\"half".utf8), named: "transcript.jsonl")
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "{\"a\":1}\n")
    }

    /// People name an agent's login after whoever pays for it.
    func testAnAccountIsANumberByNameAndById() throws {
        let acme = AgentAccount(agent: .claude, displayName: "Acme Holdings", home: URL(fileURLWithPath: "/x"), cachedIdentity: .init(organization: "Globex"))
        let target = AgentAccount(agent: .codex, displayName: "Target", home: URL(fileURLWithPath: "/y"))
        let work = AgentAccount(agent: .codex, displayName: "Work", home: URL(fileURLWithPath: "/z"))
        var identity = Self.identity
        identity.accounts = BugReportSnapshot.accounts([acme, target, work])
        let redactor = BugReportRedactor(identity)
        XCTAssertEqual(redactor.text("acme holdings and Globex are at their limit"), "account-1 and account-1 are at their limit")
        XCTAssertEqual(redactor.text("switched to Target; the target is 3"), "switched to account-2; the account-2 is 3", "however ordinary a word it is")
        XCTAssertEqual(redactor.text("Work goes on \(work.id.uuidString.lowercased())"), "account-3 goes on account-3")
    }
}
