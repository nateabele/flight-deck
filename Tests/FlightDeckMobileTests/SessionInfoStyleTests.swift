import FleetKit
import XCTest
@testable import FlightDeckMobile

final class SessionInfoStyleTests: XCTestCase {
    func testTheSwitcherTypesTheCanonicalIdIntoTheTab() {
        XCTAssertEqual(SessionInfoStyle.switchCommand("6F9619FF-8B86-D011-B42D-00C04FC964FF"),
                       "/switch-account 6F9619FF-8B86-D011-B42D-00C04FC964FF")
    }

    /// A bare `/switch-account` sent from the composer opens the account sheet, and nothing is
    /// sent: typed at the Mac it opens a terminal picker that nobody at the phone can answer
    /// (lost as `neverDelivered`, 2026-11-29).
    func testABareSwitchAccountOpensTheSheetInAClaudeTab() {
        XCTAssertTrue(SessionInfoStyle.opensAccountSheet("/switch-account", agent: "claude"))
        XCTAssertTrue(SessionInfoStyle.opensAccountSheet("  /switch-account \n", agent: "claude"))
        XCTAssertTrue(SessionInfoStyle.opensAccountSheet("/Switch-Account", agent: "claude"))
    }

    func testOnlyTheBareCommandInAClaudeTabOpensTheSheet() {
        // With a target the command moves the tab itself, which is what the sheet sends.
        XCTAssertFalse(SessionInfoStyle.opensAccountSheet(
            SessionInfoStyle.switchCommand("6F9619FF-8B86-D011-B42D-00C04FC964FF"), agent: "claude"))
        XCTAssertFalse(SessionInfoStyle.opensAccountSheet("/switch-accounts", agent: "claude"))
        XCTAssertFalse(SessionInfoStyle.opensAccountSheet("please /switch-account", agent: "claude"))
        XCTAssertFalse(SessionInfoStyle.opensAccountSheet("/switch-account", agent: "codex"))
        XCTAssertFalse(SessionInfoStyle.opensAccountSheet("/switch-account", agent: nil))
    }

    func testOnlyClaudeTabsOfferTheSwitcher() {
        XCTAssertTrue(SessionInfoStyle.canSwitch(agent: "claude"))
        XCTAssertFalse(SessionInfoStyle.canSwitch(agent: "codex"))
        XCTAssertFalse(SessionInfoStyle.canSwitch(agent: nil))
    }

    func testWindowsUseTheMacsShortLabels() {
        XCTAssertEqual(SessionInfoStyle.windowLabel("five_hour"), "5h")
        XCTAssertEqual(SessionInfoStyle.windowLabel("seven_day"), "wk")
        XCTAssertEqual(SessionInfoStyle.windowLabel("seven_day_opus"), "Opus wk")
        XCTAssertEqual(SessionInfoStyle.windowLabel("some_new_window"), "some new window")
        XCTAssertEqual(SessionInfoStyle.windowLabel("gemini-5h"), "5h")
        XCTAssertEqual(SessionInfoStyle.windowLabel("gemini-weekly"), "wk")
        XCTAssertEqual(SessionInfoStyle.windowLabel("rejected"), "Refused")
        XCTAssertEqual(SessionInfoStyle.windowLabel("retry-after"), "Retry")
        XCTAssertEqual(SessionInfoStyle.windowLabel("300m"), "5h")
        XCTAssertEqual(SessionInfoStyle.windowLabel("45m"), "45m")
        XCTAssertEqual(SessionInfoStyle.windowLabel("codex-limit:five_hour"), "5h")
    }

    func testResetTextIsRelativeWithinADayAndADayAndTimeBeyond() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(SessionInfoStyle.resetText(now.addingTimeInterval(2 * 3600 + 14 * 60), now: now), "resets in 2h 14m")
        XCTAssertEqual(SessionInfoStyle.resetText(now.addingTimeInterval(59), now: now), "resets in 1m")
        XCTAssertEqual(SessionInfoStyle.resetText(now.addingTimeInterval(-5), now: now), "reset")
        XCTAssertNil(SessionInfoStyle.resetText(nil, now: now))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let text = SessionInfoStyle.resetText(now.addingTimeInterval(3 * 86_400), now: now, calendar: calendar,
                                              locale: Locale(identifier: "en_US_POSIX"))
        // The formatter puts a narrow no-break space before AM.
        XCTAssertEqual(text?.replacingOccurrences(of: "\u{202F}", with: " "), "resets Mon 8:00 AM")
    }

    func testContextNamesItsWindowSize() {
        let at = Date()
        XCTAssertEqual(SessionInfoStyle.contextText(WireContextUsage(usedPercent: 37.4, windowSize: 200_000, readAt: at)),
                       "37% used of 200K tokens")
        XCTAssertEqual(SessionInfoStyle.contextText(WireContextUsage(usedPercent: 5, windowSize: 1_000_000, readAt: at)),
                       "5% used of 1M tokens")
        XCTAssertEqual(SessionInfoStyle.contextText(WireContextUsage(usedPercent: 5, windowSize: nil, readAt: at)), "5% used")
    }

    func testAChoiceShowsEachWindowAndItsState() {
        let account = WireAccountChoice(
            id: "a", displayName: "Summer", email: nil, state: "overSoft", isCurrent: false,
            windows: [WireUsageWindow(name: "five_hour", utilization: 0.1, resetsAt: nil),
                      WireUsageWindow(name: "seven_day", utilization: 0.804, resetsAt: nil)])
        XCTAssertEqual(SessionInfoStyle.choiceDetail(account), "5h 10% · wk 80% · near limit")
        let unread = WireAccountChoice(id: "b", displayName: "Night", email: nil, state: "unknown", isCurrent: false)
        XCTAssertEqual(SessionInfoStyle.choiceDetail(unread), "no usage reading")
    }

    func testAnOlderMacIsToldToUpdate() {
        XCTAssertEqual(SessionInfoStyle.failureText(.server(code: "out_of_scope")),
                       "Update Flight Deck on your Mac to see accounts here.")
        XCTAssertEqual(SessionInfoStyle.failureText(.disconnected), "Not connected to your Mac.")
    }

    func testTheSettingsFooterSaysHowOldTheReadingIs() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(SessionInfoStyle.settingsFooter(readAt: now.addingTimeInterval(-20), now: now), "As of just now")
        XCTAssertEqual(SessionInfoStyle.settingsFooter(readAt: now.addingTimeInterval(-180), now: now), "As of 3 min ago")
        XCTAssertEqual(SessionInfoStyle.settingsFooter(readAt: now.addingTimeInterval(-2 * 3600), now: now), "As of 2 h ago")
        XCTAssertEqual(SessionInfoStyle.settingsFooter(readAt: now.addingTimeInterval(-3 * 86400), now: now), "As of 3 d ago")
        // A clock that ran backwards is not "in the future".
        XCTAssertEqual(SessionInfoStyle.settingsFooter(readAt: now.addingTimeInterval(60), now: now), "As of just now")
    }

    func testARowWithoutALabelShowsItsValue() {
        XCTAssertEqual(WireAgentSettingRow(key: "model", title: "Model", value: "gpt-6").shown, "gpt-6")
        XCTAssertEqual(WireAgentSettingRow(key: "mode", title: "Mode", value: "plan", label: "Plan").shown, "Plan")
    }
}
