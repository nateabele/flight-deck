import XCTest
@testable import FlightDeck

/// Pins the fix for black-and-white Claude tabs: an app relaunched with `open` from inside an
/// agent's tool call inherits that call's environment — codex's `NO_COLOR=1` among it — and
/// passes it on to every tab it launches after.
final class LaunchEnvironmentTests: XCTestCase {
    /// What `open` handed the app when a codex exec inside a Flight Deck claude tab relaunched it
    /// (trimmed from the live process, 2026-10-24).
    private let agentLaunched: [String: String] = [
        "HOME": "/Users/x", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LANG": "en_US.UTF-8",
        "EDITOR": "cursor", "CLICOLOR": "1",
        "NO_COLOR": "1", "CODEX_CI": "1", "CODEX_THREAD_ID": "01a1", "CODEX_HOME": "/Users/x/.codex",
        "CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "46a4", "CLAUDE_CODE_ENTRYPOINT": "cli",
        "CLAUDE_CONFIG_DIR": "/Users/x/.claude-work", "CLAUDE_PID": "68704", "AI_AGENT": "claude-code",
        "FLIGHT_DECK_SESSION_ID": "46A4", "FLIGHTDECK_CLI": "/Applications/x", "FD_OUTLOG_BUDGET": "4",
        "FD_GUIDED": "1", "FD_GUIDE_EXPLAIN": "more", "FD_GUIDE_ROLE": "guide", "FD_GUIDE_ROOT": "/p", "FD_GUIDE_OFF": "/s/ab", "FD_AGENT_VM_HELPER": "/x/helper",
        "GIT_EDITOR": "true", "GIT_PAGER": "cat", "GH_PAGER": "cat",
    ]

    func testAnAgentLaunchedAppDropsTheAgentsVariables() {
        let strays = Set(LaunchEnvironment.strays(in: agentLaunched))
        XCTAssertEqual(strays, [
            "NO_COLOR", "CODEX_CI", "CODEX_THREAD_ID", "CODEX_HOME", "CLAUDECODE",
            "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CONFIG_DIR", "CLAUDE_PID",
            "AI_AGENT", "FLIGHT_DECK_SESSION_ID", "FLIGHTDECK_CLI", "FD_OUTLOG_BUDGET",
            "FD_GUIDED", "FD_GUIDE_EXPLAIN", "FD_GUIDE_ROLE", "FD_GUIDE_ROOT", "FD_GUIDE_OFF",
            "GIT_EDITOR", "GIT_PAGER", "GH_PAGER",
        ])
    }

    /// A Dock or Finder launch carries only what the user put in launchd: a `NO_COLOR` there is
    /// theirs, and stays.
    func testAnOrdinaryLaunchKeepsEverything() {
        let env = ["HOME": "/Users/x", "NO_COLOR": "1", "GIT_PAGER": "cat", "CODEX_HOME": "/Users/x/.codex"]
        XCTAssertEqual(LaunchEnvironment.strays(in: env), [])
    }

    /// With the control socket off (`FlightDeckControlSocket`), a guided tab's shell carries no
    /// session id. An app opened from it would hand `FD_GUIDED=1` to every tab, and to the codex and
    /// OpenCode servers it starts, which outlive it.
    func testAnAppOpenedFromAGuidedTabWithoutASessionIDDropsTheGuidedVariables() {
        XCTAssertEqual(
            LaunchEnvironment.strays(in: ["HOME": "/x", "FD_GUIDED": "1", "FD_GUIDE_ROLE": "guide", "FLIGHTDECK_GUIDE_BIN": "/b"]),
            ["FD_GUIDED", "FD_GUIDE_ROLE", "FLIGHTDECK_GUIDE_BIN"])
    }

    /// Whatever guided mode adds to a tab next has to be one the scrub drops.
    func testEveryVariableOfAGuidedTabIsDropped() {
        let tab = GuideLaunch.environment(guided: true, explainMore: true, worker: false, guideBinary: URL(fileURLWithPath: "/b"),
                                          root: "/p", offMarker: URL(fileURLWithPath: "/s/ab"))
        XCTAssertEqual(tab.count, 6)
        XCTAssertEqual(LaunchEnvironment.strays(in: tab), tab.keys.sorted())
        XCTAssertEqual(LaunchEnvironment.strays(in: GuideLaunch.standDown), ["FD_GUIDED"], "an ordinary codex thread's command")
    }

    func testAnyOneMarkerIsEnough() {
        for marker in ["CLAUDECODE", "CODEX_CI", "CODEX_THREAD_ID", "FLIGHT_DECK_SESSION_ID", "AI_AGENT"] {
            XCTAssertEqual(
                Set(LaunchEnvironment.strays(in: [marker: "1", "NO_COLOR": "1", "HOME": "/x"])),
                [marker, "NO_COLOR"], marker)
        }
    }
}
