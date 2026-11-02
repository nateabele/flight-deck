import FleetKit
import XCTest
@testable import FlightDeck

/// What the Mac does with a phone's lost-message report: which project it belongs to, when to
/// stop sending agents after it, and what the agent is told.
final class LostMessageDispatchTests: XCTestCase {
    private typealias Policy = LostMessageDispatchPolicy

    private let t0 = Date(timeIntervalSince1970: 2_000_000)
    private let deck = Policy.Project(id: UUID(), path: "/Users/n/Projects/flight-deck", remotes: [])
    private let other = Policy.Project(id: UUID(), path: "/Users/n/Projects/website", remotes: [])

    private func report(
        session: UUID = UUID(), stage: String = "neverApplied", reason: String? = nil
    ) -> LostMessageReport {
        LostMessageReport(
            messageToken: UUID(), session: session, stage: stage, failureReason: reason,
            textLength: 11, textPreview: "ship the ui", sentAt: Date(timeIntervalSince1970: 1_999_000),
            acceptedAt: Date(timeIntervalSince1970: 1_999_001), deliveredAt: nil, failedAt: nil,
            detectedAt: Date(timeIntervalSince1970: 1_999_100), activity: "idle", waitingFor: nil,
            connection: "connected", appBuild: "1.2 (34)"
        )
    }

    // MARK: matching

    func testADirectoryNamedFlightDeckIsTheRepo() {
        XCTAssertTrue(Policy.isFlightDeckRepo(path: "/a/b/flight-deck", remotes: []))
        XCTAssertTrue(Policy.isFlightDeckRepo(path: "/a/b/flight-deck/", remotes: []))
    }

    func testARemoteNamingFlightDeckIsTheRepoWhateverTheDirectoryIsCalled() {
        XCTAssertTrue(Policy.isFlightDeckRepo(
            path: "/a/b/fd-checkout", remotes: ["git@github.com:nate/flight-deck.git"]))
        XCTAssertTrue(Policy.isFlightDeckRepo(
            path: "/a/b/fd-checkout", remotes: ["https://github.com/nate/other", "https://github.com/x/flight-deck"]))
    }

    func testOtherProjectsAreNotTheRepo() {
        XCTAssertFalse(Policy.isFlightDeckRepo(path: "/a/b/flight-deck-site", remotes: []))
        XCTAssertFalse(Policy.isFlightDeckRepo(path: "/a/b/website", remotes: ["git@github.com:nate/site.git"]))
    }

    func testRemoteURLsAreReadFromAGitConfig() {
        let config = """
        [core]
        \trepositoryformatversion = 0
        [remote "origin"]
        \turl = git@github.com:nate/flight-deck.git
        \tfetch = +refs/heads/*:refs/remotes/origin/*
        [remote "backup"]
        \turl = https://example.com/backup.git
        [branch "master"]
        \tremote = origin
        """
        XCTAssertEqual(GitRemotes.urls(inConfig: config),
                       ["git@github.com:nate/flight-deck.git", "https://example.com/backup.git"])
    }

    // MARK: deciding

    func testNoFlightDeckProjectOpenMeansNoDispatch() {
        var policy = Policy()
        XCTAssertEqual(policy.decide(token: UUID(), report: report(), projects: [other], now: t0), .noProject)
        XCTAssertEqual(policy.decide(token: UUID(), report: report(), projects: [], now: t0), .noProject)
    }

    func testAFlightDeckProjectGetsADispatchWithThePrompt() {
        var policy = Policy()
        let r = report()
        guard case .dispatch(let project, let prompt) = policy.decide(
            token: UUID(), report: r, projects: [other, deck], now: t0
        ) else { return XCTFail("expected a dispatch") }
        XCTAssertEqual(project, deck)
        XCTAssertEqual(prompt, Policy.prompt(for: r))
    }

    func testTheSameReportTokenIsOnlyEverActedOnOnce() {
        var policy = Policy()
        let token = UUID(), r = report()
        _ = policy.decide(token: token, report: r, projects: [deck], now: t0)
        XCTAssertEqual(policy.decide(token: token, report: r, projects: [deck], now: t0.addingTimeInterval(1)),
                       .duplicate)
    }

    func testOneAgentPerSessionAndStageEveryThirtyMinutes() {
        var policy = Policy()
        let session = UUID()
        func ask(_ stage: String, at seconds: TimeInterval) -> Policy.Decision {
            policy.decide(token: UUID(), report: report(session: session, stage: stage),
                          projects: [deck], now: t0.addingTimeInterval(seconds))
        }
        guard case .dispatch = ask("noAck", at: 0) else { return XCTFail("first dispatches") }
        guard case .suppressed = ask("noAck", at: 29 * 60) else { return XCTFail("same key inside 30 min") }
        guard case .dispatch = ask("neverApplied", at: 29 * 60) else { return XCTFail("a different stage is its own key") }
        guard case .dispatch = ask("noAck", at: 30 * 60) else { return XCTFail("30 min later it may dispatch again") }
    }

    func testAtMostThreeAgentsAnHourOverall() {
        var policy = Policy()
        func ask(at seconds: TimeInterval) -> Policy.Decision {
            policy.decide(token: UUID(), report: report(), projects: [deck],
                          now: t0.addingTimeInterval(seconds))
        }
        for n in 0..<3 {
            guard case .dispatch = ask(at: TimeInterval(n * 10)) else { return XCTFail("\(n) dispatches") }
        }
        guard case .suppressed(let why) = ask(at: 100) else { return XCTFail("fourth is suppressed") }
        XCTAssertTrue(why.contains("hour"), why)
        guard case .dispatch = ask(at: 3600 + 1) else { return XCTFail("the window slides") }
    }

    func testASuppressedReportDoesNotSpendTheHourlyBudget() {
        var policy = Policy()
        let session = UUID()
        func ask(_ s: UUID, at seconds: TimeInterval) -> Policy.Decision {
            policy.decide(token: UUID(), report: report(session: s), projects: [deck],
                          now: t0.addingTimeInterval(seconds))
        }
        _ = ask(session, at: 0)
        for n in 1...5 { _ = ask(session, at: TimeInterval(n)) }   // five cooldown suppressions
        guard case .dispatch = ask(UUID(), at: 10) else { return XCTFail("budget has 2 left") }
        guard case .dispatch = ask(UUID(), at: 11) else { return XCTFail("budget has 1 left") }
    }

    func testNoProjectDoesNotSpendBudgetEither() {
        var policy = Policy()
        for _ in 0..<5 { _ = policy.decide(token: UUID(), report: report(), projects: [], now: t0) }
        guard case .dispatch = policy.decide(token: UUID(), report: report(), projects: [deck], now: t0)
        else { return XCTFail("nothing was spent") }
    }

    // MARK: the prompt

    func testThePromptStatesTheReportInFullAndTheTask() {
        let r = report(stage: "neverDelivered", reason: "Your Mac stayed busy")
        let prompt = Policy.prompt(for: r)
        XCTAssertTrue(prompt.contains("lost a message"), prompt)
        XCTAssertTrue(prompt.contains("root cause"), prompt)
        XCTAssertTrue(prompt.contains("branch"), prompt)
        XCTAssertTrue(prompt.contains("\"messageToken\" : \"\(r.messageToken.uuidString)\""), prompt)
        XCTAssertTrue(prompt.contains("\"stage\" : \"neverDelivered\""), prompt)
        XCTAssertTrue(prompt.contains("\"failureReason\" : \"Your Mac stayed busy\""), prompt)
        XCTAssertTrue(prompt.contains("\"textPreview\" : \"ship the ui\""), prompt)
        XCTAssertTrue(prompt.contains("\"appBuild\" : \"1.2 (34)\""), prompt)
        XCTAssertTrue(prompt.contains("\"detectedAt\" : \""), prompt)
    }

    func testThePromptIsASingleSubmittableMessage() {
        // `PromptText` refuses control characters other than newline; a prompt the store would
        // reject is a dispatch that opens a tab and types nothing.
        XCTAssertNotNil(PromptText(Policy.prompt(for: report())))
    }
}
