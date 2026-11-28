import Darwin
import XCTest
@testable import IntakeKit

/// agy's Google token lasts an hour and its CLI takes a new one only near the end of it, so a
/// Gemini turn's login is renewed while the turn runs instead of refused at the start
/// (2026-11-27: every Gemini seat was refused for half of each hour).
final class AgentTokenRenewalTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fd-renewal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private static func agyItem(access: String, expiry: Date) -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let json = """
            {"token":{"access_token":"\(access)","refresh_token":"DECOY-REFRESH","expiry":"\(formatter.string(from: expiry))"}}
            """
        return Data(("go-keyring-base64:" + Data(json.utf8).base64EncodedString()).utf8)
    }

    private func token() -> String? {
        (try? Data(contentsOf: folder.appendingPathComponent("token"))).map { String(decoding: $0, as: UTF8.self) }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(condition(), what)
    }

    /// The Polish 5 case: a token with 26 minutes left is staged as it is, with no refresh, and
    /// the plan says when the proxy needs the next one.
    func testAnAgyTokenWithMinutesLeftIsStagedAndMarkedForRenewal() throws {
        let expiry = Date().addingTimeInterval(26 * 60)
        let refreshes = LockedList()
        let login = AgentLogin(keychain: { _ in Self.agyItem(access: "LIVE", expiry: expiry) },
                               refresh: { agent, _ in refreshes.append(agent.rawValue) })
        let plan = try login.stage(.gemini, environment: [:], arguments: [])
        XCTAssertEqual(plan.token, "LIVE")
        XCTAssertEqual(try XCTUnwrap(plan.renewsBefore).timeIntervalSince(expiry), 0, accuracy: 0.01)
        XCTAssertEqual(refreshes.items, [])
    }

    /// Only agy's login is renewed during a turn; the others still need 30 minutes up front.
    func testOnlyGeminiHasTheShortMinimumLife() {
        XCTAssertEqual(AgentLogin.minimumLife(for: .gemini), AgentLogin.geminiMinimumLife)
        XCTAssertLessThan(AgentLogin.geminiMinimumLife, AgentLogin.geminiRefreshWindow,
                          "a token short of the minimum must be one agy will refresh")
        for agent in [AgentID.claude, .codex, .grok, .opencode] { XCTAssertEqual(AgentLogin.minimumLife(for: agent), 30 * 60) }
        let item = Data(#"{"claudeAiOauth":{"accessToken":"A","expiresAt":\#(Int(Date().addingTimeInterval(10 * 60).timeIntervalSince1970 * 1000))}}"#.utf8)
        XCTAssertThrowsError(try AgentLogin.withoutRefresh(.claude, item, now: Date()))
    }

    /// `renewedToken` runs agy's refresh first, then reads the keychain; other agents get nil.
    func testTheRenewedTokenIsReadAfterAgysRefresh() throws {
        let fresh = LockedBox<Bool>()
        let later = Date().addingTimeInterval(59 * 60)
        let login = AgentLogin(keychain: { _ in
            Self.agyItem(access: fresh.value == true ? "NEW" : "OLD", expiry: fresh.value == true ? later : Date())
        }, refresh: { _, _ in fresh.set(true) })
        let renewed = try XCTUnwrap(login.renewedToken(.gemini, environment: [:]))
        XCTAssertEqual(renewed.token, "NEW")
        XCTAssertEqual(renewed.expiry.timeIntervalSince(later), 0, accuracy: 0.01)
        XCTAssertNil(login.renewedToken(.claude, environment: [:]))
    }

    /// Before the lead nothing is asked; inside it the newer token lands as `token`, once.
    func testANewerTokenReachesTheProxyFolderOnlyInsideTheLead() {
        let clock = LockedBox<Date>()
        let start = Date()
        clock.set(start)
        let asked = LockedList()
        let renewal = AgentTokenRenewal(folder: folder, expiry: start.addingTimeInterval(600), lead: 60, tick: 0.05,
                                        now: { clock.value ?? Date() }) {
            asked.append("ask")
            return ("NEXT", start.addingTimeInterval(4200))
        }
        defer { renewal.stop() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(asked.items, [], "ten minutes left: not asked yet")
        XCTAssertNil(token())

        clock.set(start.addingTimeInterval(550))
        waitUntil("the newer token is handed over") { token() == "NEXT" }
        XCTAssertEqual(renewal.expiry.timeIntervalSince(start), 4200, accuracy: 0.01)
        let count = asked.items.count
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(asked.items.count, count, "the new token has an hour: not asked again")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        XCTAssertEqual(leftovers, ["token"], "no temporary file is left behind")
    }

    /// A refresh that gives back the same token (agy keeps it until close to its expiry) writes
    /// nothing, and the renewal keeps asking.
    func testATokenThatIsNoNewerIsNotWritten() {
        let expiry = Date().addingTimeInterval(30)
        let asked = LockedList()
        let renewal = AgentTokenRenewal(folder: folder, expiry: expiry, lead: 60, tick: 0.05) {
            asked.append("ask")
            return ("SAME", expiry)
        }
        defer { renewal.stop() }
        waitUntil("asked more than once") { asked.items.count >= 3 }
        XCTAssertNil(token())
    }
}
