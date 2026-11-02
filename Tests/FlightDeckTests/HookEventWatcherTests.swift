import XCTest
import FleetKit
@testable import FlightDeck

@MainActor
final class HookEventWatcherTests: XCTestCase {
    private var dir: URL!
    private let a = UUID(uuidString: "b16a1e73-b93e-4493-a396-46adc4cf02ee")!
    private let b = UUID(uuidString: "c27b2f84-c04f-45a4-b407-57bed5df13ff")!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fd-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func append(_ event: String, _ id: UUID) throws {
        let line = #"{"hook_event_name":"\#(event)","session_id":"\#(id.uuidString.lowercased())"}"# + "\n"
        let url = dir.appendingPathComponent("events.ndjson")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try handle.close()
        } else {
            try Data(line.utf8).write(to: url)
        }
    }

    func testReportsReadinessPerSession() throws {
        var seen: [UUID: ComposerReadiness] = [:]
        let watcher = HookEventWatcher(directory: dir, clock: nil) { changes in
            seen.merge(changes) { _, new in new }
        }
        try append("SessionStart", a)
        try append("SessionStart", b)
        try append("SessionEnd", b)
        watcher.drain()

        XCTAssertEqual(seen[a], .live)
        XCTAssertEqual(seen[b], .absent, "two sessions must not blur together")
    }

    func testOnlyReportsChanges() throws {
        var batches: [[UUID: ComposerReadiness]] = []
        let watcher = HookEventWatcher(directory: dir, clock: nil) { batches.append($0) }
        try append("SessionStart", a)
        watcher.drain()
        try append("PostToolUse", a)
        try append("Stop", a)
        watcher.drain()

        XCTAssertEqual(batches.first?[a], .live)
        XCTAssertEqual(
            batches.count, 1,
            "a second read that only reconfirms .live must not re-emit"
        )
    }

    /// **The escape hatch that keeps `testOnlyReportsChanges` above from making a reset
    /// one-way.** `SessionStore` demotes a tab's readiness when no registry row names its
    /// conversation — to `.absent` on a confirmed death, `.unknown` on weaker evidence,
    /// regardless of what this map last held for it — and the deaths that demotion exists for
    /// are exactly the ones that log no `SessionEnd`, so for a tab this map DOES hold `.live`
    /// for, it is still holding it when the demotion happens. A claude resumed in that tab
    /// reuses the same `session_id`, so its `SessionStart` would fold to `.live`, compare
    /// equal, and never be emitted: the store would stay wherever the demotion left it — the
    /// legacy screen grammar after `.unknown`, or refusing every injection after `.absent` —
    /// for the rest of the process's life. Safe, and silently the feature switching itself
    /// off.
    func testForgettingASessionMakesItsNextEventNewsAgain() throws {
        var batches: [[UUID: ComposerReadiness]] = []
        let watcher = HookEventWatcher(directory: dir, clock: nil) { batches.append($0) }
        try append("SessionStart", a)
        watcher.drain()
        XCTAssertEqual(batches.count, 1, "the premise")

        watcher.forget(a)
        try append("SessionStart", a)
        watcher.drain()

        XCTAssertEqual(batches.count, 2, "a forgotten session's next event is news, not a repeat")
        XCTAssertEqual(batches.last?[a], .live)
    }

    /// Forgetting is per session, not a flush. A shared log carries every tab's events, so a
    /// reset on one tab must not make every other tab re-announce itself into the store.
    func testForgettingOneSessionLeavesAnotherDeduped() throws {
        var batches: [[UUID: ComposerReadiness]] = []
        let watcher = HookEventWatcher(directory: dir, clock: nil) { batches.append($0) }
        try append("SessionStart", a)
        try append("SessionStart", b)
        watcher.drain()

        watcher.forget(a)
        try append("PreToolUse", a)
        try append("PreToolUse", b)
        watcher.drain()

        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(batches.last?.keys.map { $0 }, [a],
                       "only the forgotten session re-reports")
    }

    func testAMissingDirectoryIsNotAnError() {
        let watcher = HookEventWatcher(
            directory: dir.appendingPathComponent("nope"), clock: nil
        ) { _ in XCTFail("nothing to report") }
        watcher.drain()
    }

    func testGarbageLinesAreSkippedWithoutLosingLaterOnes() throws {
        var seen: [UUID: ComposerReadiness] = [:]
        let watcher = HookEventWatcher(directory: dir, clock: nil) { seen.merge($0) { _, n in n } }
        let url = dir.appendingPathComponent("events.ndjson")
        try Data("garbage\n".utf8).write(to: url)
        try append("SessionStart", a)
        watcher.drain()

        XCTAssertEqual(seen[a], .live)
    }

    /// Simulates a relaunch: the shared log already carries a stale `.live` for `a` from a
    /// session the previous run never got a graceful `SessionEnd` for (`SessionReaper` tears
    /// sessions down by signal escalation, not a clean exit). Session ids are stable across
    /// resume, so replaying that backlog would attach the stale `.live` to the *resumed*
    /// tab and suppress the `.unknown` fallback during exactly the window it exists to
    /// cover — this pins that the watcher never does that, while still picking up events
    /// that arrive after it exists.
    func testDoesNotReplayContentThatPredatesConstruction() throws {
        try append("SessionStart", a)

        var seen: [UUID: ComposerReadiness] = [:]
        let watcher = HookEventWatcher(directory: dir, clock: nil) { seen.merge($0) { _, n in n } }
        watcher.drain()
        XCTAssertNil(seen[a], "content already on disk at construction must not be replayed")

        try append("SessionStart", b)
        watcher.drain()
        XCTAssertEqual(seen[b], .live, "an event appended after construction is still read")
    }

    // MARK: - Compaction

    private var log: URL { dir.appendingPathComponent("events.ndjson") }
    private var aside: URL { dir.appendingPathComponent("events.ndjson.rotated") }

    /// **A caught-up drain past the threshold sets the file aside, and the next drain
    /// deletes it** — and nothing in between is lost: the fresh file a writer creates after
    /// the rename is read from its first byte.
    func testACaughtUpLogPastTheThresholdIsRotatedAwayAndTheFreshFileReadFromZero() throws {
        var seen: [UUID: ComposerReadiness] = [:]
        // A line here is ~85 bytes: two cross 128, the one fresh line after rotation does not.
        let watcher = HookEventWatcher(directory: dir, clock: nil, rotationThreshold: 128) {
            seen.merge($0) { _, new in new }
        }
        try append("SessionStart", a)
        try append("PostToolUse", a)
        watcher.drain()
        XCTAssertEqual(seen[a], .live)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "set aside once caught up")
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path))

        try append("SessionStart", b)   // the next writer creates a fresh file
        watcher.drain()
        XCTAssertEqual(seen[b], .live, "the fresh file is all news, read from byte 0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path), "and the old one is gone")
    }

    /// **A line a writer lands in the old file just after the rename still arrives.** A hook
    /// that opened the file before the rename writes into the renamed inode; the next drain
    /// reads the rotated file's tail before deleting it.
    func testALineWrittenIntoTheFileJustAfterItsRotationIsStillRead() throws {
        var seen: [UUID: ComposerReadiness] = [:]
        let watcher = HookEventWatcher(directory: dir, clock: nil, rotationThreshold: 64) {
            seen.merge($0) { _, new in new }
        }
        try append("SessionStart", a)
        try append("PostToolUse", a)
        watcher.drain()

        let late = #"{"hook_event_name":"SessionEnd","session_id":"\#(a.uuidString.lowercased())"}"# + "\n"
        let handle = try FileHandle(forWritingTo: aside)
        handle.seekToEndOfFile()
        handle.write(Data(late.utf8))
        try handle.close()
        watcher.drain()

        XCTAssertEqual(seen[a], .absent, "the late line in the rotated file was read")
    }

    /// Below the threshold the file is left alone, and so is a log the watcher has not read to
    /// its end — rotating then would throw away lines nobody has seen.
    func testASmallLogIsLeftWhereItIs() throws {
        let watcher = HookEventWatcher(directory: dir, clock: nil) { _ in }
        try append("SessionStart", a)
        watcher.drain()
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
    }

    /// **The 3.5 GB case: a huge log already on disk at launch.** It is history, so the first
    /// look skips it — and the first drain, caught up by definition, sets it aside; the second
    /// deletes it. A rotated file a previous run left behind is deleted at construction.
    func testAHugeLogFromBeforeLaunchIsRotatedAwayWithoutBeingRead() throws {
        for _ in 0..<10 { try append("SessionStart", a) }
        try Data("stale\n".utf8).write(to: aside)
        var seen: [UUID: ComposerReadiness] = [:]
        let watcher = HookEventWatcher(directory: dir, clock: nil, rotationThreshold: 64) {
            seen.merge($0) { _, new in new }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path), "a leftover is history")

        watcher.drain()
        watcher.drain()
        XCTAssertNil(seen[a], "history is never replayed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
    }

    /// **A different file at the path is read from zero, not skipped.** Another instance
    /// sharing the directory may rotate the log; the fresh file it leaves is smaller than this
    /// watcher's offset, which a size check alone reads as a shrink and jumps to the end of —
    /// losing every event in it.
    func testALogReplacedByAnotherRotatorIsReadFromItsStart() throws {
        var seen: [UUID: ComposerReadiness] = [:]
        let watcher = HookEventWatcher(directory: dir, clock: nil) { seen.merge($0) { _, new in new } }
        for _ in 0..<5 { try append("PostToolUse", a) }
        watcher.drain()

        try FileManager.default.moveItem(at: log, to: dir.appendingPathComponent("elsewhere"))
        try append("SessionStart", b)
        watcher.drain()
        XCTAssertEqual(seen[b], .live)
    }
}

@MainActor
final class HookEventWatcherDialogTests: XCTestCase {
    /// The dialog callback is fed by the same drain as readiness: a PermissionRequest that
    /// carries no call id is attributed through the PreToolUse logged just before it.
    func testPermissionRequestIsAttributedThroughTheWatcher() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fd-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sid = UUID()
        var got: [DialogAttribution.Change] = []
        let watcher = HookEventWatcher(directory: dir, clock: nil, onChange: { _ in },
                                       onDialog: { got += $0 })
        let base = #""session_id":"\#(sid.uuidString.lowercased())","tool_name":"Bash","tool_input":{"command":"rm -rf x"}"#
        let lines = #"{"hook_event_name":"PreToolUse",\#(base),"agent_id":"a28ad87b","tool_use_id":"toolu_X"}"# + "\n"
            + #"{"hook_event_name":"PermissionRequest",\#(base),"agent_id":"a28ad87b"}"# + "\n"
        try Data(lines.utf8).write(to: dir.appendingPathComponent("events.ndjson"))
        watcher.drain()
        XCTAssertEqual(got, [.raised(sid, PendingDialog(agentID: "a28ad87b", callID: "toolu_X"))])
    }

    /// **Pared lines attribute exactly as raw ones did.** The writer now sends the tool input
    /// only as a digest; a `PreToolUse` written that way and a `PermissionRequest` still raw
    /// (a hook that ran under an older plugin, mid-upgrade) must still match.
    func testAParedPreToolUseMatchesALegacyRawPermissionRequest() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fd-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sid = UUID()
        var got: [DialogAttribution.Change] = []
        let watcher = HookEventWatcher(directory: dir, clock: nil, onChange: { _ in },
                                       onDialog: { got += $0 })
        let pre = try XCTUnwrap(HookEventLine.pare(Data(
            #"{"hook_event_name":"PreToolUse","session_id":"\#(sid.uuidString.lowercased())","tool_name":"Bash","tool_input":{"description":"d","command":"rm -rf x"},"tool_use_id":"toolu_Y","cwd":"/w"}"#.utf8)))
        XCTAssertFalse(String(decoding: pre, as: UTF8.self).contains("rm -rf"), "the premise: pared")
        let request = #"{"hook_event_name":"PermissionRequest","session_id":"\#(sid.uuidString.lowercased())","tool_name":"Bash","tool_input":{"command":"rm -rf x","description":"d"}}"# + "\n"
        try (pre + Data(request.utf8)).write(to: dir.appendingPathComponent("events.ndjson"))
        watcher.drain()
        XCTAssertEqual(got, [.raised(sid, PendingDialog(agentID: nil, callID: "toolu_Y"))])
    }
}

/// **A subagent's dialog outlives a Flight Deck relaunch.** A release swap relaunches the app
/// while every tab's claude keeps running, and a background subagent's permission dialog stays
/// on screen through it. The watcher used to start at the end of the log and keep its
/// attribution only in memory, so the relaunched app forgot whose dialog it was: the tab read
/// `waiting` / "permission prompt" with no `openPromptCall`, and the phone could neither show
/// nor answer it ("Skills", 2026-11-02: raised 23:48:55, relaunch 00:01:09, stuck from then on).
@MainActor
final class HookEventWatcherRelaunchTests: XCTestCase {
    private var dir: URL!
    private let sid = UUID(uuidString: "5b2266cd-d8f4-47c6-a37c-1ff2bacc4f01")!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("fd-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var log: URL { dir.appendingPathComponent("events.ndjson") }

    private func append(_ lines: [String]) throws {
        let data = Data(lines.map { $0 + "\n" }.joined().utf8)
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.seekToEndOfFile()
            handle.write(data)
            try handle.close()
        } else {
            try data.write(to: log)
        }
    }

    private func line(_ event: String, call: String? = "toolu_Q", agent: String? = "a4007ba5dd16f59f1") -> String {
        var fields = [#""hook_event_name":"\#(event)""#,
                      #""session_id":"\#(sid.uuidString.lowercased())""#,
                      #""tool_name":"Bash""#, #""tool_input_digest":"bc91""#]
        if let agent { fields.append(#""agent_id":"\#(agent)""#) }
        if let call { fields.append(#""tool_use_id":"\#(call)""#) }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func watcher(threshold: UInt64 = 1 << 20,
                         dialogs: @escaping ([DialogAttribution.Change]) -> Void,
                         readiness: @escaping ([UUID: ComposerReadiness]) -> Void = { _ in }) -> HookEventWatcher {
        HookEventWatcher(directory: dir, clock: nil, rotationThreshold: threshold,
                         onChange: readiness, onDialog: dialogs)
    }

    private let raised = PendingDialog(agentID: "a4007ba5dd16f59f1", callID: "toolu_Q")

    func testAPendingSubagentDialogSurvivesARelaunch() throws {
        let first = watcher(dialogs: { _ in })
        try append([line("PreToolUse"), line("PermissionRequest", call: nil)])
        first.drain()

        var got: [DialogAttribution.Change] = []
        let second = watcher(dialogs: { got += $0 })
        second.drain()
        XCTAssertEqual(got, [.raised(sid, raised)])
    }

    func testADialogRaisedWhileTheAppWasDownIsAttributedAtLaunch() throws {
        try append([line("SessionStart", call: nil, agent: nil),
                    line("PreToolUse"), line("PermissionRequest", call: nil)])
        var got: [DialogAttribution.Change] = []
        var ready: [UUID: ComposerReadiness] = [:]
        let w = watcher(dialogs: { got += $0 }, readiness: { ready.merge($0) { _, n in n } })
        w.drain()
        XCTAssertEqual(got, [.raised(sid, raised)])
        XCTAssertNil(ready[sid], "readiness still never replays history; only the attribution does")
    }

    func testADialogAnsweredBeforeTheRelaunchIsNotRestored() throws {
        let first = watcher(dialogs: { _ in })
        try append([line("PreToolUse"), line("PermissionRequest", call: nil), line("PostToolUse")])
        first.drain()

        var got: [DialogAttribution.Change] = []
        let second = watcher(dialogs: { got += $0 })
        second.drain()
        XCTAssertEqual(got, [])
    }

    func testADialogAnsweredWhileTheAppWasDownIsNotRestored() throws {
        let first = watcher(dialogs: { _ in })
        try append([line("PreToolUse"), line("PermissionRequest", call: nil)])
        first.drain()
        try append([line("PostToolUse")])

        var got: [DialogAttribution.Change] = []
        let second = watcher(dialogs: { got += $0 })
        second.drain()
        XCTAssertEqual(got, [], "the backlog's PostToolUse clears what the last run left pending")
    }

    /// The log is rotated away once it passes the threshold, which deletes the very lines that
    /// named the dialog. The attribution must not live only in them.
    func testAPendingDialogOutlivesTheLogsRotation() throws {
        let first = watcher(threshold: 64, dialogs: { _ in })
        try append([line("PreToolUse"), line("PermissionRequest", call: nil)])
        first.drain()
        first.drain()
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "the premise: rotated away")

        var got: [DialogAttribution.Change] = []
        let second = watcher(threshold: 64, dialogs: { got += $0 })
        second.drain()
        XCTAssertEqual(got, [.raised(sid, raised)])
    }

    func testARestoredDialogIsReportedOnlyOnce() throws {
        let first = watcher(dialogs: { _ in })
        try append([line("PreToolUse"), line("PermissionRequest", call: nil)])
        first.drain()

        var got: [DialogAttribution.Change] = []
        let second = watcher(dialogs: { got += $0 })
        second.drain()
        second.drain()
        XCTAssertEqual(got, [.raised(sid, raised)])
    }
}
