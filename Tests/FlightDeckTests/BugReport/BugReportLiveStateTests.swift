import GuideKit
import XCTest
@testable import FlightDeck

/// Facts only memory holds. Each case is a bug whose diagnosis waited on one of them.
@MainActor
final class BugReportLiveStateTests: XCTestCase {
    private let project = URL(fileURLWithPath: "/tmp/bug-report-live", isDirectory: true)

    private func live(_ snapshot: BugReportSnapshot) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: BugReportLiveState.completed(snapshot)) as? [String: Any])
    }

    /// d896ab134 and the first failures of the diagnostics spec: a tab that looks alive, with no
    /// shell and no client behind it, and a phone message that will never be typed.
    func testATabSaysWhetherAnythingIsBehindItAndWhatWaitsToBeTyped() throws {
        let preferences = PreferencesStore(persistence: nil)
        preferences.autoRetriesAPIErrors = true
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        let session = store.newSession(in: project)
        XCTAssertTrue(store.rename(session.id, to: "a private title"))
        _ = store.submitPrompt("a private message", token: UUID(), to: session.id)
        var draft = BugReportDraft(kind: .bug, area: .tabs, title: "t", description: "d")
        draft.session = session.id
        let snapshot = BugReportSnapshot.take(draft, store: store, fleet: nil)
        XCTAssertEqual(snapshot.subjectProject, session.workingDirectory)
        let state = try live(snapshot)
        let tab = try XCTUnwrap((state["tabs"] as? [[String: Any]])?.first { $0["id"] as? String == session.id.uuidString })
        XCTAssertEqual(tab["isSubject"] as? Bool, true)
        XCTAssertEqual(tab["hasShellProcess"] as? Bool, false)
        XCTAssertEqual(tab["hasSurface"] as? Bool, false)
        XCTAssertEqual(tab["terminalAttached"] as? String, "no daemon")
        XCTAssertNotNil(tab["conversationOnDisk"])
        // 444898e75: an agent whose requests failed all night, because this was off.
        XCTAssertEqual((state["settings"] as? [String: Any])?["retryAPIErrors"] as? Bool, true)
        XCTAssertNotNil(state["displayCanDraw"])
        let text = String(decoding: BugReportLiveState.completed(snapshot), as: UTF8.self)
        XCTAssertFalse(text.contains("private"), text)
        XCTAssertEqual(tab["titleCharacters"] as? Int, "a private title".count)
    }

    /// A guided agent that asks, or never asks, does so because of the brief's state: its gates act only on
    /// a confirmed one. The brief itself is what the person is building, so not a word of it goes.
    func testAProjectSaysWhetherItIsGuidedAndHowItsBriefStandsWithoutTheBrief() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bug-report-guided-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let guided = GuideProject(root: root.appendingPathComponent("guided")), plain = GuideProject(root: root.appendingPathComponent("plain"))
        for folder in [guided, plain] { try FileManager.default.createDirectory(at: folder.guideDirectory, withIntermediateDirectories: true) }
        let preferences = PreferencesStore(persistence: nil)
        preferences.guideMode = .guided
        var off = preferences.projectSettings(plain.root.path)
        off.guided = false
        preferences.setProjectSettings(plain.root.path, off)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        let tab = store.newSession(in: guided.root)
        store.newSession(in: plain.root)
        var draft = BugReportDraft(kind: .struggle, area: .guided, title: "t", description: "d")
        draft.session = tab.id
        func rows() throws -> [[String: Any]] {
            let text = String(decoding: BugReportLiveState.completed(BugReportSnapshot.take(draft, store: store, fleet: nil)), as: UTF8.self)
            for word in ["marzipan", "quince"] { XCTAssertFalse(text.contains(word), text) }
            return try XCTUnwrap((JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["projects"] as? [[String: Any]])
        }
        func brief() throws -> String? { try rows().first { $0["isSubject"] as? Bool == true }?["brief"] as? String }

        XCTAssertEqual(try rows().first { $0["isSubject"] as? Bool == true }?["guided"] as? Bool, true)
        XCTAssertEqual(try brief(), "absent")
        for folder in [guided, plain] { try Data("# A marzipan shop\n".utf8).write(to: folder.briefURL) }
        try Data("## 2026-12-15T00:00:00Z — quince\n".utf8).write(to: guided.decisionsURL)
        XCTAssertEqual(try brief(), "draft")
        try Brief.confirm(in: guided, via: "card", now: Date())
        XCTAssertEqual(try brief(), "confirmed")
        try Data("# A marzipan shop, with quince\n".utf8).write(to: guided.briefURL)
        XCTAssertEqual(try brief(), "stale")

        let other = try XCTUnwrap(try rows().first { $0["isSubject"] as? Bool == false })
        XCTAssertEqual(other["guided"] as? Bool, false)
        XCTAssertNil(other["brief"], "a brief governs nothing in a project that is not guided")
    }

    /// The report is cut to fixed words, and a state it does not know would arrive as `<word>`.
    func testTheReportKnowsTheWordOfEveryBriefState() throws {
        let confirmation = BriefConfirmation(digest: "", confirmedAt: Date(), via: "card")
        let states: [BriefState] = [.absent, .draft(digest: ""), .confirmed(confirmation), .stale(confirmation, currentDigest: "")]
        let redactor = BugReportRedactor(.init(home: "/Users/x", login: "x", fullName: "", machineNames: []))
        for state in states { XCTAssertEqual(redactor.code(state.label), state.label) }
    }

    /// 2898117a0: a status file outlived its agent, and macOS gave its pid to another program.
    func testAStatusFileIsShownBesideWhenItsProcessReallyStarted() throws {
        let rows: [[String: Any]] = [["pid": Int(getpid()), "startedAt": "2020-01-01T00:00:00Z"], ["pid": 99_999_999]]
        let snapshot = BugReportSnapshot(live: try JSONSerialization.data(withJSONObject: ["statusFiles": rows]))
        let shown = try XCTUnwrap(try live(snapshot)["statusFiles"] as? [[String: Any]])
        let started = try XCTUnwrap((shown[0]["pidStartedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
        XCTAssertLessThan(abs(started.timeIntervalSinceNow), 86_400)
        XCTAssertEqual(shown[1]["pidStartedAt"] as? String, "no such process")
    }

    /// 512a9b5f5: a `br` that never came back froze its swarm.
    func testACommandThatHangsIsListedWithItsAge() throws {
        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleep.arguments = ["30"]
        try sleep.run()
        defer { sleep.terminate() }
        let commands = try XCTUnwrap(try live(BugReportSnapshot(live: Data("{}".utf8)))["commandsRunning"] as? [[String: Any]])
        let mine = try XCTUnwrap(commands.first { $0["pid"] as? Int == Int(sleep.processIdentifier) })
        XCTAssertEqual(mine["name"] as? String, "sleep")
        XCTAssertNotNil(mine["seconds"] as? Int)
    }
}
