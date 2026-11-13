import FleetKit
import XCTest

/// `flightdeck infra seed-key`: parsing, and the GitHub half (`SeedKeySteps`), where every
/// outward-facing step is printed and runs only on a yes.
final class SeedKeyStepsTests: XCTestCase {
    private var out: [String] = []
    private var err: [String] = []
    private var ran: [[String]] = []
    private var asked: [String] = []
    private var answer = false
    /// What `gh` answers, by its subcommand.
    private var gh: [String: (Int32, String)] = [:]

    private func hooks() -> InfraRunnerHooks {
        InfraRunnerHooks(send: { _ in 0 }, expect: { _, _ in }, out: { self.out.append($0) }, err: { self.err.append($0) },
                         finish: { _ in }, confirm: { self.asked.append($0); return self.answer },
                         exec: { argv in
                             self.ran.append(argv)
                             return self.gh[argv[3]] ?? (0, "")
                         })
    }

    private let key = WireSeedKey(repo: "QuarryApp/quarry", remote: "origin", ref: "master",
                                  publicKey: "ssh-ed25519 AAAANEW flightdeck-seed QuarryApp/quarry", fingerprint: "SHA256:new",
                                  path: "/state/seed-keys/github.com/QuarryApp/quarry/id_ed25519", title: "flightdeck-seed-cloudq2")

    private func steps(_ verb: InfraCommand.SeedKeyVerb, yes: Bool = false, key: WireSeedKey? = nil) -> Int32 {
        SeedKeySteps(key: key ?? self.key, machine: "cloudq2", verb: verb, yes: yes, hooks: hooks()).run()
    }

    private var stdout: String { out.joined(separator: "\n") }

    func testParsing() throws {
        XCTAssertEqual(try CLIArguments.parse(["infra", "seed-key", "cloudq2"]).command, .infra(.seedKey(name: "cloudq2", action: .show, yes: false)))
        XCTAssertEqual(try CLIArguments.parse(["infra", "seed-key", "cloudq2", "register", "--yes"]).command,
                       .infra(.seedKey(name: "cloudq2", action: .register, yes: true)))
        XCTAssertThrowsError(try CLIArguments.parse(["infra", "seed-key", "cloudq2", "nuke"]))
        XCTAssertThrowsError(try CLIArguments.parse(["infra", "seed-key"]))
        XCTAssertEqual(InfraCommand.seedKey(name: "q", action: .register, yes: false).request(cwd: "/r"),
                       .seedKey(name: "q", cwd: "/r", action: .create))
    }

    func testShowRunsNothing() {
        XCTAssertEqual(steps(.show), 0)
        XCTAssertTrue(ran.isEmpty); XCTAssertTrue(asked.isEmpty)
        XCTAssertTrue(stdout.contains("gh repo deploy-key add /state/seed-keys/github.com/QuarryApp/quarry/id_ed25519.pub --repo QuarryApp/quarry --title flightdeck-seed-cloudq2"), stdout)
        XCTAssertTrue(stdout.contains("\"Allow write access\" unchecked"), stdout)
    }

    /// The registration is outward-facing: shown, asked, and nothing runs on a no.
    func testRegisterAsksAndANoRunsNothing() {
        XCTAssertEqual(steps(.register), 0)
        XCTAssertEqual(asked, ["Add this read-only deploy key to github.com/QuarryApp/quarry now?"])
        XCTAssertTrue(ran.isEmpty)
        XCTAssertTrue(stdout.contains("not added"), stdout)
    }

    func testRegisterOnAYesAddsItReadOnly() {
        answer = true
        XCTAssertEqual(steps(.register), 0)
        XCTAssertEqual(ran, [["gh", "repo", "deploy-key", "add", "/state/seed-keys/github.com/QuarryApp/quarry/id_ed25519.pub",
                              "--repo", "QuarryApp/quarry", "--title", "flightdeck-seed-cloudq2"]])
        XCTAssertFalse(ran.joined().contains { $0.contains("allow-write") || $0 == "-w" })
    }

    func testYesSkipsTheQuestionButNotThePrintout() {
        XCTAssertEqual(steps(.register, yes: true), 0)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(ran.count, 1)
        XCTAssertTrue(stdout.contains("gh repo deploy-key add"), stdout)
    }

    func testAFailedAddExitsOne() {
        gh["add"] = (1, "HTTP 422: key is already in use")
        XCTAssertEqual(steps(.register, yes: true), 1)
        XCTAssertTrue(err.joined().contains("key is already in use"), "\(err)")
    }

    /// Rotate deletes the old key's GitHub entry, found by its key (never by title alone), then
    /// adds the new one: two confirmed steps.
    func testRotateDeletesTheOldEntryByKeyThenAddsTheNew() {
        answer = true
        gh["list"] = (0, #"[{"id":7,"key":"ssh-ed25519 AAAAOTHER","title":"flightdeck-seed-cloudq2"},{"id":9,"key":"ssh-ed25519 AAAAOLD","title":"old"}]"#)
        let rotated = WireSeedKey(repo: key.repo, remote: "origin", ref: "master", publicKey: key.publicKey, fingerprint: "SHA256:new",
                                  path: key.path, title: key.title, previousPublicKey: "ssh-ed25519 AAAAOLD flightdeck-seed QuarryApp/quarry")
        XCTAssertEqual(steps(.rotate, key: rotated), 0)
        XCTAssertEqual(ran.map { $0[3] }, ["list", "delete", "add"])
        XCTAssertEqual(ran[1], ["gh", "repo", "deploy-key", "delete", "9", "--repo", "QuarryApp/quarry"])
        XCTAssertEqual(asked.count, 2)
    }

    func testRemoveOffersToDeleteTheGitHubKeyAndANoKeepsIt() {
        gh["list"] = (0, #"[{"id":9,"key":"ssh-ed25519 AAAAOLD","title":"flightdeck-seed-cloudq2"}]"#)
        let removed = WireSeedKey(repo: key.repo, remote: "origin", ref: "master", publicKey: nil, fingerprint: nil, path: nil,
                                  title: key.title, previousPublicKey: "ssh-ed25519 AAAAOLD flightdeck-seed QuarryApp/quarry")
        XCTAssertEqual(steps(.remove, key: removed), 0)
        XCTAssertEqual(ran.map { $0[3] }, ["list"], "listing reads; the delete waited for a yes")
        XCTAssertTrue(stdout.contains("gh repo deploy-key delete 9 --repo QuarryApp/quarry"), stdout)
        XCTAssertTrue(stdout.contains("syncs its full history"), stdout)
    }

    func testShellLineQuotesWhatNeedsIt() {
        XCTAssertEqual(SeedKeySteps.shellLine(["gh", "add", "/Users/n/Library/Application Support/Flight Deck/k.pub"]),
                       "gh add '/Users/n/Library/Application Support/Flight Deck/k.pub'")
    }
}
