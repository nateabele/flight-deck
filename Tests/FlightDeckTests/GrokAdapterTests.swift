import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// Fixture helpers shared by the grok test classes. Every file is synthetic, in the shapes the
/// live probe of grok 1.0.30 recorded.
enum GrokFixture {
    static func url(_ name: String) throws -> URL {
        let dot = name.lastIndex(of: ".")!
        return try XCTUnwrap(Bundle(for: GrokScreenTests.self).url(
            forResource: String(name[..<dot]), withExtension: String(name[name.index(after: dot)...]),
            subdirectory: "Fixtures/Grok"), "missing fixture \(name)")
    }
    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }
    static func lines(_ name: String) throws -> [String] {
        String(decoding: try data(name), as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

/// `GrokTimelineMapper` and `GrokOpenPromptReader`.
final class GrokTimelineMapperTests: XCTestCase {
    func testTheConversationAndItsToolCallMapToRows() throws {
        let items = try GrokFixture.lines("updates.synthetic.jsonl").enumerated()
            .flatMap { GrokTimelineMapper.items(inLine: $0.element, at: $0.offset * 100) }
        XCTAssertEqual(items.map(\.kind), [.userTurn, .thinking, .toolCall, .toolResult, .assistantText],
                       "hook bookkeeping, the status-less update and turn_completed map to nothing")
        XCTAssertEqual(items[0].body.text, "Write hello to a.txt")
        XCTAssertEqual(items[2].body.tool, "write")
        XCTAssertEqual(items[2].body.callID, "call-1")
        XCTAssertEqual(items[3].body.callID, "call-1")
        XCTAssertEqual(items[3].body.text, "Wrote 5 bytes")
        XCTAssertFalse(items[3].body.isError)
        XCTAssertEqual(items[4].body.text, "Done. I wrote the file.")
        XCTAssertNotNil(items[0].at)
    }

    func testAQuestionIsAPromptWhoseBodyParsesAsQuestions() throws {
        let items = try GrokFixture.lines("updates-open-question.synthetic.jsonl")
            .flatMap { GrokTimelineMapper.items(inLine: $0, at: 0) }
        let prompt = try XCTUnwrap(items.last)
        XCTAssertEqual(prompt.kind, .prompt)
        XCTAssertEqual(PromptQuestion.all(toolInput: prompt.body.text).first?.options.map(\.label), ["Red", "Blue"])
    }

    func testAFailedResultIsAnError() {
        let line = #"{"timestamp":1,"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"failed","content":[{"type":"content","content":{"type":"text","text":"User rejected the execution for tool `write`"}}]}}}"#
        let item = GrokTimelineMapper.items(inLine: line, at: 0).first
        XCTAssertEqual(item?.kind, .toolResult)
        XCTAssertEqual(item?.body.isError, true)
    }

    private func source(_ name: String) throws -> [SourceLine] {
        try GrokFixture.lines(name).enumerated().map { SourceLine(offset: $0.offset * 100, text: $0.element) }
    }

    func testAnUnansweredCallWhileWaitingIsTheOpenPermission() throws {
        let open = GrokOpenPromptReader().openPrompt(
            inTranscriptTail: try source("updates-open-permission.synthetic.jsonl"), activity: .waiting)
        XCTAssertEqual(open, .permission(callID: "call-9", tool: "write", summary: "/tmp/proj/a.txt"))
    }

    func testAnOpenQuestionIsTheOpenPrompt() throws {
        let open = GrokOpenPromptReader().openPrompt(
            inTranscriptTail: try source("updates-open-question.synthetic.jsonl"), activity: .waiting)
        guard case .question(let id, let questions)? = open else { return XCTFail("\(String(describing: open))") }
        XCTAssertEqual(id, "call-q")
        XCTAssertEqual(questions.first?.question, "Red or blue?")
    }

    func testNothingIsOpenWhenAnsweredOrNotWaiting() throws {
        let reader = GrokOpenPromptReader()
        XCTAssertNil(reader.openPrompt(inTranscriptTail: try source("updates.synthetic.jsonl"), activity: .waiting))
        XCTAssertNil(reader.openPrompt(inTranscriptTail: try source("updates-open-permission.synthetic.jsonl"), activity: .busy))
    }
}

/// `GrokStatusFold` and `GrokRuntime`: status from `events.jsonl`, questions from `updates.jsonl`.
@MainActor
final class GrokStatusTests: XCTestCase {
    private func fold(_ names: [String]) throws -> (GrokStatusFold, [AgentEvent]) {
        var fold = GrokStatusFold()
        var events: [AgentEvent] = []
        for name in names {
            for line in try GrokFixture.lines(name) {
                let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                if name.hasPrefix("events") { events += fold.apply(eventRecord: record) }
                else { fold.apply(updateRecord: record) }
            }
        }
        return (fold, events)
    }

    /// An auto-allowed request resolves in the same millisecond; the write's request does not,
    /// and that unmatched one is the card.
    func testAnUnmatchedPermissionRequestIsWaiting() throws {
        XCTAssertEqual(try fold(["events-permission-open.synthetic.jsonl"]).0.activity, .waiting)
    }

    func testTheTurnEndingSettlesIdleAndSaysSo() throws {
        let (state, events) = try fold(["events-permission-open.synthetic.jsonl", "events-turn-ended.synthetic.jsonl"])
        XCTAssertEqual(state.activity, .idle)
        XCTAssertEqual(events, [.turnEnded])
    }

    func testACancelledTurnIsAnAbort() throws {
        let (state, events) = try fold(["events-permission-open.synthetic.jsonl", "events-cancelled.synthetic.jsonl"])
        XCTAssertEqual(state.activity, .idle)
        XCTAssertEqual(events, [.turnEnded, .turnAborted])
    }

    /// `ask_user_question` is auto-allowed and then runs until answered: only the transcript
    /// shows the card.
    func testAnOpenQuestionIsWaitingAndItsResultClosesIt() throws {
        var (state, _) = try fold(["updates-open-question.synthetic.jsonl"])
        XCTAssertEqual(state.activity, .waiting)
        state.apply(.closed("call-q"))
        XCTAssertEqual(state.activity, .idle)
    }

    /// The plan-review overlay (`exit_plan_mode`) is auto-allowed too, then waits for a/s/c/q:
    /// without this the tab read `busy` for as long as the plan sat unreviewed.
    func testAnOpenPlanReviewIsWaitingAndItsResultClosesIt() {
        var state = GrokStatusFold()
        _ = state.apply(eventType: "turn_started", outcome: nil)
        let opened = #"{"params":{"update":{"sessionUpdate":"tool_call","toolCallId":"call-p","title":"exit_plan_mode","rawInput":{},"_meta":{"x.ai/tool":{"name":"exit_plan_mode"}}}}}"#
        let closed = #"{"params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"call-p","status":"completed"}}}"#
        func record(_ line: String) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        }
        state.apply(updateRecord: record(opened))
        XCTAssertEqual(state.activity, .waiting)
        state.apply(updateRecord: record(closed))
        XCTAssertEqual(state.activity, .busy)
    }

    func testMidTurnWorkIsBusyEvenWithoutTheTurnStart() {
        var state = GrokStatusFold()
        _ = state.apply(eventType: "mcp_server_connected", outcome: nil)
        XCTAssertEqual(state.activity, .idle, "launch bookkeeping is not a turn")
        _ = state.apply(eventType: "phase_changed", outcome: nil)
        XCTAssertEqual(state.activity, .busy)
    }

    // MARK: Runtime

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("grok-rt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testTheRuntimeReportsLiveThenTheFoldedActivityAndAManualTitle() throws {
        let id = UUID()
        let directory = root.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id.uuidString.lowercased())")
        let transcript = directory.appendingPathComponent("updates.jsonl")
        let runtime = GrokRuntime()
        var events: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: id, transcriptURL: transcript), for: UUID()) { events.append($0) }
        runtime.drainForTesting()
        XCTAssertEqual(events, [], "nothing on disk yet: no status at all")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try GrokFixture.data("events-permission-open.synthetic.jsonl").write(to: directory.appendingPathComponent("events.jsonl"))
        try GrokFixture.data("summary-manual.synthetic.json").write(to: directory.appendingPathComponent("summary.json"))
        runtime.drainForTesting()
        XCTAssertEqual(events, [.lifecycle(.live), .activity(.idle), .activity(.busy), .activity(.waiting),
                                .title("my renamed session")],
                       "read_file's auto-allowed request/resolve pair is not a card; write's open request is")
    }

    /// `send --wait` ends on `waiting`, so a card announced for a tool grok auto-allowed ended the
    /// wait mid-turn, and the phone was notified of a prompt that was never up (live, 2026-11-04).
    func testAnAutoAllowedToolInOnePassNeverReportsWaiting() throws {
        let id = UUID()
        let directory = root.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"turn_started"}"#, #"{"type":"tool_started","tool_name":"run_terminal_command"}"#,
            #"{"type":"permission_requested","tool_name":"run_terminal_command"}"#,
            #"{"type":"permission_resolved","tool_name":"run_terminal_command","decision":"allow","wait_ms":0}"#,
            #"{"type":"turn_ended","outcome":"completed"}"#,
        ]
        let runtime = GrokRuntime()
        var events: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: id, transcriptURL: directory.appendingPathComponent("updates.jsonl")),
                           for: UUID()) { events.append($0) }
        runtime.drainForTesting()
        // Written after the attach: a file that predates the watcher is read from its end.
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: directory.appendingPathComponent("events.jsonl"))
        runtime.drainForTesting()
        XCTAssertTrue(events.contains(.activity(.busy)), "the pass was read: \(events)")
        XCTAssertFalse(events.contains(.activity(.waiting)), "\(events)")
    }

    /// The parent's `subagents/<child>/meta.json` is the only place a running child shows; the
    /// count never reached the sidebar or the phone before (live: a 25 s subagent read 0 throughout).
    func testRunningSubagentsAreCountedAndTheCountFallsWhenTheyFinish() throws {
        let id = UUID()
        let directory = root.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id.uuidString.lowercased())")
        let child = directory.appendingPathComponent("subagents/01a1a739-b982-7863-a7d6-369aaf015d47")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let meta = child.appendingPathComponent("meta.json")
        try Data(#"{"status":"running"}"#.utf8).write(to: meta)
        try Data(#"{"type":"turn_started"}"#.utf8 + Data("\n".utf8)).write(to: directory.appendingPathComponent("events.jsonl"))
        let runtime = GrokRuntime()
        var events: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: id, transcriptURL: directory.appendingPathComponent("updates.jsonl")),
                           for: UUID()) { events.append($0) }
        runtime.drainForTesting()
        XCTAssertTrue(events.contains(.subagentCount(1)), "\(events)")
        try Data(#"{"status":"completed"}"#.utf8).write(to: meta)
        runtime.drainForTesting()
        XCTAssertEqual(events.last, .subagentCount(0))
        runtime.drainForTesting()
        XCTAssertEqual(events.filter { if case .subagentCount = $0 { true } else { false } }.count, 2, "on change only")
    }

    /// A fresh `grok -s` writes no events line until its first prompt (verified live), so the
    /// process registry is what makes it a live, idle tab — and its removal what ends that.
    func testTheProcessRegistryMakesAQuietSessionLiveAndItsExitAbsent() throws {
        let id = UUID()
        let directory = root.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let registry = root.appendingPathComponent("active_sessions.json")
        let runtime = GrokRuntime()
        var events: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: id, transcriptURL: directory.appendingPathComponent("updates.jsonl")),
                           for: UUID()) { events.append($0) }
        let entry = #"[{"session_id":"\#(id.uuidString.lowercased())","pid":1,"cwd":"/tmp/proj","opened_at":"x"}]"#
        try Data(entry.utf8).write(to: registry)
        runtime.drainForTesting()
        XCTAssertEqual(events, [.lifecycle(.live), .activity(.idle)])
        try Data("[]".utf8).write(to: registry)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: registry.path)
        runtime.drainForTesting()
        XCTAssertEqual(events.last, .lifecycle(.absent))
    }

    /// grok writes its last lines as it quits, in the same poll that sees it leave the registry.
    /// Measured live (2026-11-04): those lines brought the tab straight back to live and idle.
    func testLinesWrittenOnTheWayOutDoNotReviveAQuitSession() throws {
        let id = UUID()
        let directory = root.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(id.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let registry = root.appendingPathComponent("active_sessions.json")
        let events = directory.appendingPathComponent("events.jsonl")
        let runtime = GrokRuntime()
        var seen: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: id, transcriptURL: directory.appendingPathComponent("updates.jsonl")),
                           for: UUID()) { seen.append($0) }
        let entry = #"[{"session_id":"\#(id.uuidString.lowercased())","pid":1,"cwd":"/tmp/proj","opened_at":"x"}]"#
        try Data(entry.utf8).write(to: registry)
        try Data().write(to: events)
        runtime.drainForTesting()
        XCTAssertEqual(seen.last, .activity(.idle))

        try Data("[]".utf8).write(to: registry)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: registry.path)
        try Data(#"{"type":"turn_ended","outcome":"completed"}"#.utf8 + Data("\n".utf8)).write(to: events)
        let before = seen.count
        runtime.drainForTesting()
        let after = Array(seen[before...])
        XCTAssertEqual(after.first, .lifecycle(.absent))
        XCTAssertFalse(after.contains(.lifecycle(.live)), "the exit's own lines are not a relaunch")
        XCTAssertFalse(after.contains { if case .activity = $0 { true } else { false } }, "no status after the exit")
    }

    /// `grok -r` reopens a session in the cwd it was born in, so the directory the binding
    /// guessed may not be the one grok writes.
    func testTheRuntimeFollowsASessionFoundUnderAnotherCwd() throws {
        let id = UUID()
        let guessed = root.appendingPathComponent("sessions/%2Fhere/\(id.uuidString.lowercased())/updates.jsonl")
        let real = root.appendingPathComponent("sessions/%2Fthere/\(id.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let runtime = GrokRuntime()
        var events: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: id, transcriptURL: guessed), for: UUID()) { events.append($0) }
        runtime.drainForTesting()
        try GrokFixture.data("events-turn-ended.synthetic.jsonl").write(to: real.appendingPathComponent("events.jsonl"))
        runtime.drainForTesting()
        XCTAssertEqual(events.first, .lifecycle(.live))
        XCTAssertTrue(events.contains(.turnEnded))
    }
}

/// `GrokAdapter`'s commands, environment, identity and files.
@MainActor
final class GrokAdapterTests: XCTestCase {
    private let id = UUID(uuidString: "0199C6A0-1111-7AAA-8BBB-000000000001")!
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("grok-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func session() -> Session {
        var session = Session(title: "g", workingDirectory: "/tmp/proj", agent: .grok)
        session.pinnedConversationID = id
        return session
    }

    func testLaunchMintsTheSessionIdAndResumeCarriesItsOwnFallback() {
        let adapter = GrokAdapter(home: { self.home })
        let s = session()
        let binding = adapter.binding(for: s)
        XCTAssertEqual(adapter.launchCommand(binding, s, .grok(GrokOptions())),
                       "grok -s 0199c6a0-1111-7aaa-8bbb-000000000001\n")
        XCTAssertEqual(adapter.resumeCommand(binding, s, .grok(GrokOptions(model: "grok-4.7-build-fast", effort: "low"))),
                       Self.resume("0199c6a0-1111-7aaa-8bbb-000000000001", " -m 'grok-4.7-build-fast' --effort 'low'"))
    }

    private static func resume(_ id: String, _ flags: String) -> String {
        #"sh -c 'id=$1; shift; grok -r "$id" "$@" || grok -s "$id" "$@"' sh "# + id + flags + "\n"
    }

    /// A resume is typed into a tty that is still in canonical mode, which drops a line past
    /// 1023 bytes: with the orientation carried twice the command was cut mid-flag and the
    /// reopened tab never started grok (measured live, 2026-11-04).
    func testAResumeWithTheBundledOrientationFitsOneCanonicalTtyLine() throws {
        let root = try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
        // Built as `SessionStore.adapter(for:)` builds it.
        let adapter = GrokAdapter(home: { self.home }, orientation: AgentOrientation.text(root: root),
                                  orientationFile: AgentOrientation.file(root: root))
        let s = session()
        for command in [adapter.resumeCommand(adapter.binding(for: s), s,
                                              .grok(GrokOptions(model: "grok-4.7-build-fast", effort: "xhigh"))),
                        adapter.launchCommand(adapter.binding(for: s), s,
                                              .grok(GrokOptions(model: "grok-4.7-build-fast", effort: "xhigh")))] {
            XCTAssertLessThan(command.utf8.count, 1023, "\(command.utf8.count) bytes")
            XCTAssertEqual(command.components(separatedBy: adapter.rulesFlag()).count, 2, "the rules ride once")
        }
    }

    /// The shell reads the orientation file into `--rules`, so grok gets the whole text even
    /// though the typed line no longer carries it. A path with a space, as Application Support has.
    func testTheRulesFileIsReadBackWholeByTheShell() throws {
        let folder = home.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("session-start.md")
        let text = "You are in `FD`.\n- it's \"here\" $HOME\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let adapter = GrokAdapter(home: { self.home }, orientation: text, orientationFile: file)
        let argument = String(adapter.rulesFlag().dropFirst(" --rules ".count))
        for shell in ["/bin/zsh", "/bin/sh"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-c", "printf '%s' \(argument)"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            let read = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(read, "You are in `FD`.\n- it's \"here\" $HOME", shell)
        }
    }

    /// Asked per tab, because one account's adapter starts guided and other projects alike. The
    /// second path still has to fit the tty line, and a plain tab's command must not move by a byte.
    func testGrokRulesCarryTheGuidedOrientationOnlyWhenGuided() throws {
        let bundle = Bundle(for: Self.self)
        let root = try XCTUnwrap(ClaudePluginLocation.directory(bundle: bundle))
        let guide = try XCTUnwrap(GuidePluginLocation.directory(bundle: bundle)).appendingPathComponent("context/guided-start.md")
        let plain = GrokAdapter(home: { self.home }, orientation: AgentOrientation.text(root: root),
                                orientationFile: AgentOrientation.file(root: root))
        var adapter = plain
        adapter.guideFile = { $0.workingDirectory == "/guided" ? guide : nil }
        let options = AgentOptions.grok(GrokOptions(model: "grok-4.7-build-fast", effort: "xhigh"))
        let other = session(), guided = Session(title: "t", workingDirectory: "/guided", agent: .grok)

        for command in [adapter.launchCommand, adapter.resumeCommand] {
            XCTAssertTrue(command(adapter.binding(for: guided), guided, options).contains(guide.path))
        }
        XCTAssertEqual(adapter.launchCommand(adapter.binding(for: other), other, options),
                       plain.launchCommand(plain.binding(for: other), other, options))
        XCTAssertEqual(adapter.resumeCommand(adapter.binding(for: other), other, options),
                       plain.resumeCommand(plain.binding(for: other), other, options))

        // With the paths a release build has, which are longer than the test bundle's may be.
        let support = URL(fileURLWithPath: "/Users/somebody-with-a-long-name/Library/Application Support/Flight Deck")
        adapter.orientationFile = support.appendingPathComponent("claude-plugin-release/context/session-start.md")
        adapter.guideFile = { _ in support.appendingPathComponent("guide-plugin-release/context/guided-start.md") }
        XCTAssertLessThan(adapter.resumeCommand(adapter.binding(for: guided), guided, options).utf8.count, 1023)
    }

    /// The sentence that says where the skills are is the one part a guided tab can do without. A line
    /// too long for the tty never starts grok at all.
    func testTheSkillFilesAreLeftOutOfALineThatWouldNotFit() throws {
        let support = URL(fileURLWithPath: "/Users/somebody-with-a-long-name/Library/Application Support/Flight Deck")
        var adapter = GrokAdapter(home: { self.home }, orientation: "normal",
                                  orientationFile: support.appendingPathComponent("claude-plugin-release/context/session-start.md"))
        adapter.guideFile = { _ in support.appendingPathComponent("guide-plugin-release/context/guided-start.md") }
        let note = GuideLaunch.skillFolder(guidePack: support.appendingPathComponent("guide-plugin-release"))
        adapter.guideNote = { _ in note }
        let tab = session(), binding = adapter.binding(for: tab)
        for (command, flags) in [(adapter.launchCommand, 0), (adapter.resumeCommand, 0), (adapter.resumeCommand, 400)] {
            let options = AgentOptions.grok(GrokOptions(model: "grok-4.7-build-fast" + String(repeating: "x", count: flags), effort: "xhigh"))
            let line = command(binding, tab, options)
            XCTAssertLessThan(line.utf8.count, 1023)
            XCTAssertTrue(line.contains("guided-start.md"), line)
            XCTAssertEqual(line.contains("SKILL.md"), flags == 0, line)
        }
    }

    func testTheShellReadsBothOrientationsIntoOneRulesArgument() throws {
        let first = home.appendingPathComponent("first one.md"), second = home.appendingPathComponent("it's two.md")
        try "normal\n".write(to: first, atomically: true, encoding: .utf8)
        try "guided $HOME\n".write(to: second, atomically: true, encoding: .utf8)
        let adapter = GrokAdapter(home: { self.home }, orientation: "normal", orientationFile: first)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", "printf '[%s]' \(adapter.rulesFlag(guide: second).dropFirst(" --rules ".count))"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "[normal\nguided $HOME]")
        // No plugin folder to read from: both texts go inline.
        XCTAssertEqual(GrokAdapter(home: { self.home }, orientation: "normal").rulesFlag(guide: second), " --rules 'normal guided $HOME'")
    }

    func testTheOrientationRidesOnEveryLaunchAsOneQuotedRulesLine() {
        let adapter = GrokAdapter(home: { self.home }, orientation: "You are in `FD`.\n- it's here\n\n- and here  ")
        let s = session()
        let binding = adapter.binding(for: s)
        let rules = #" --rules 'You are in `FD`. - it'\''s here - and here'"#
        XCTAssertEqual(adapter.launchCommand(binding, s, .grok(GrokOptions())),
                       "grok -s 0199c6a0-1111-7aaa-8bbb-000000000001\(rules)\n")
        XCTAssertEqual(adapter.resumeCommand(binding, s, .grok(GrokOptions(effort: "low"))),
                       Self.resume("0199c6a0-1111-7aaa-8bbb-000000000001", " --effort 'low'\(rules)"))
    }

    func testTheBundledOrientationBecomesASingleLineRulesFlag() throws {
        let root = try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let adapter = GrokAdapter(home: { self.home }, orientation: AgentOrientation.text(root: root))
        XCTAssertTrue(adapter.rulesFlag().hasPrefix(" --rules 'You are running in a Flight Deck tab."))
        XCTAssertFalse(adapter.rulesFlag().contains("\n"))
        XCTAssertEqual(GrokAdapter(home: { self.home }).rulesFlag(), "")
    }

    func testTheTranscriptIsUpdatesJsonlUnderThePercentEncodedCwd() {
        let adapter = GrokAdapter(home: { self.home })
        XCTAssertEqual(adapter.binding(for: session()).transcriptURL?.path,
                       home.path + "/sessions/%2Ftmp%2Fproj/0199c6a0-1111-7aaa-8bbb-000000000001/updates.jsonl")
    }

    func testAnExistingSessionDirectoryWinsOverTheComputedOne() throws {
        let existing = home.appendingPathComponent("sessions/%2Felsewhere/0199c6a0-1111-7aaa-8bbb-000000000001")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        XCTAssertEqual(GrokAdapter(home: { self.home }).binding(for: session()).transcriptURL?.deletingLastPathComponent().path,
                       existing.path)
    }

    /// The tab's SHELL gets the compat switches and never `HOME`; the account binding gets both
    /// homes, as `GrokProfile` binds them for planning.
    func testEnvironmentIsolatesTheTabAndBindsTheAccountsHomes() {
        let adapter = GrokAdapter()
        XCTAssertEqual(adapter.launchEnvironment["GROK_CLAUDE_HOOKS_ENABLED"], "0")
        XCTAssertEqual(adapter.launchEnvironment["GROK_CODEX_MCPS_ENABLED"], "0")
        XCTAssertNil(adapter.launchEnvironment["HOME"])
        XCTAssertNil(adapter.launchEnvironment["GROK_MEMORY"], "a person's grok keeps its memory")
        let account = AgentAccount(agent: .grok, displayName: "K", home: URL(fileURLWithPath: "/tmp/grok-k"))
        let env = adapter.environment(for: account)
        XCTAssertEqual(env["GROK_HOME"], "/tmp/grok-k")
        XCTAssertEqual(env["HOME"], "/tmp/grok-k")
        XCTAssertEqual(env["GROK_CLAUDE_SKILLS_ENABLED"], "0")
    }

    func testIdentityIsTheSingleEmailInAuthJson() throws {
        XCTAssertEqual(GrokAdapter.identity(fromHomeData: try GrokFixture.data("auth.synthetic.json"))?.email,
                       "pilot@example.com")
        let two = #"{"a::1":{"email":"x@example.com"},"a::2":{"email":"y@example.com"}}"#
        XCTAssertNil(GrokAdapter.identity(fromHomeData: Data(two.utf8)), "two logins: no answer, not a wrong one")
        XCTAssertNil(GrokAdapter.identity(fromHomeData: Data("{}".utf8)))
    }

    func testTheTitleIsReadFromSummaryJsonBesideTheTranscript() throws {
        let directory = home.appendingPathComponent("s")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try GrokFixture.data("summary.synthetic.json").write(to: directory.appendingPathComponent("summary.json"))
        XCTAssertEqual(GrokAdapter.title(fromTranscriptAt: directory.appendingPathComponent("updates.jsonl")),
                       "Write Hello To A File")
    }

    func testCapabilitiesAreStated() {
        XCTAssertNotNil(AgentID.grok.textChannel)
        XCTAssertNotNil(AgentID.grok.dialogDriver)
        XCTAssertNotNil(AgentID.grok.openPromptReader)
        XCTAssertNotNil(AgentID.grok.searchCorpus)
        XCTAssertNil(AgentID.grok.renameTyping, "one-shot /rename through the text channel")
        XCTAssertNil(AgentID.grok.turnRecovery)
        XCTAssertFalse(AgentID.grok.negotiatesIdentity)
        XCTAssertEqual(AgentID.grok.exitCommand, "/quit")
        XCTAssertEqual(AgentID.grok.interruptKey, .controlC)
        XCTAssertEqual(AgentID.claude.interruptKey, .escape)
        XCTAssertEqual(GrokAdapter().loginInvocation(for: AgentAccount(agent: .grok, displayName: "K", home: home)),
                       LoginInvocation(command: "grok login", inject: nil))
    }
}

/// `GrokSearchCorpus`, `GrokBillingSource` and `GrokRoutingCapabilities`.
@MainActor
final class GrokCorpusAndUsageTests: XCTestCase {
    private var home: URL!
    private var project: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("grok-corpus-\(UUID().uuidString)")
        home = base.appendingPathComponent("home")
        project = base.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home.deletingLastPathComponent())
    }

    func testTheCorpusFindsAProjectsSessionsAndIndexesTheConversation() throws {
        let id = "0199c6a0-1111-7aaa-8bbb-000000000001"
        let cwd = project.resolvingSymlinksInPath().path
        let directory = home.appendingPathComponent("sessions")
            .appendingPathComponent(GrokSessionFiles.encodedDirectoryName(forWorkingDirectory: cwd))
            .appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var summary = try XCTUnwrap(JSONSerialization.jsonObject(with: GrokFixture.data("summary.synthetic.json")) as? [String: Any])
        summary["info"] = ["id": id, "cwd": cwd]
        try JSONSerialization.data(withJSONObject: summary).write(to: directory.appendingPathComponent("summary.json"))
        try GrokFixture.data("updates.synthetic.jsonl").write(to: directory.appendingPathComponent("updates.jsonl"))

        let account = AgentAccount(agent: .grok, displayName: "K", home: home)
        let refs = GrokSearchCorpus().transcripts(forProjects: [project.path], accounts: [account])
        let ref = try XCTUnwrap(refs.first)
        XCTAssertEqual(refs.count, 1)
        XCTAssertEqual(ref.conversationID, id)
        XCTAssertEqual(ref.agent, .grok)
        XCTAssertNil(ref.provenance)
        XCTAssertEqual(GrokSearchCorpus().conversationName(inLines: [], for: ref), .authoritative("Write Hello To A File"))

        let messages = try GrokFixture.lines("updates.synthetic.jsonl").flatMap {
            GrokSearchCorpus().indexedMessages(inLine: $0, conversationID: id, at: 0)
        }
        XCTAssertEqual(messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(messages.map(\.text), ["Write hello to a.txt", "Done. I wrote the file."])
        XCTAssertNotNil(messages[0].timestamp)
    }

    func testAHeadlessSessionIsRankedAutomated() throws {
        let data = Data(#"{"info":{"id":"x","cwd":"/p"},"session_kind":"headless","generated_title":"T"}"#.utf8)
        XCTAssertEqual(GrokSearchCorpus.meta(fromSummary: data), .init(cwd: "/p", title: "T", headless: true))
    }

    func testTheNewestBillingLineIsTheWeeklyWindow() throws {
        let text = String(decoding: try GrokFixture.data("unified-billing.synthetic.jsonl"), as: UTF8.self)
        let found = try XCTUnwrap(GrokBillingSource.windows(inLogTail: text))
        XCTAssertEqual(found.windows.count, 1)
        XCTAssertEqual(found.windows[0].name, "weekly")
        XCTAssertEqual(found.windows[0].utilization, 0.375, accuracy: 0.0001)
        XCTAssertEqual(found.windows[0].resetsAt, GrokBillingSource.date(from: "2026-10-14T20:15:34.608Z"))
        XCTAssertNotNil(found.windows[0].resetsAt, "microsecond +00:00 stamps parse")
        XCTAssertNotNil(found.readAt)
        XCTAssertNil(GrokBillingSource.windows(inLogTail: "{\"msg\":\"other\"}\n"))
    }

    func testRoutingOffersTheProfilesModelsAndMapsOverridesToGrokOptions() async {
        let caps = GrokRoutingCapabilities()
        let models = await caps.modelCatalog().value
        XCTAssertEqual(models?.map(\.id), GrokProfile().modelCatalog.aliases)
        XCTAssertEqual(caps.knobSchema["effort"], GrokProfile().modelCatalog.effortValues)
        guard case .supported(let options) = caps.applying(LaunchOverrides(model: "grok-4.6", knobs: ["effort": "low"]),
                                                           to: .grok(GrokOptions())) else { return XCTFail() }
        XCTAssertEqual(options, .grok(GrokOptions(model: "grok-4.6", effort: "low")))
        guard case .unsupported = caps.applying(LaunchOverrides(model: nil, knobs: ["speed": "x"]), to: .grok(GrokOptions()))
        else { return XCTFail("an unknown knob is refused") }
        guard case .unsupported? = try? await caps.resetContext(Session(title: "g", workingDirectory: "/tmp", agent: .grok))
        else { return XCTFail("reset is refused until a grok tab can follow /new") }
    }
}
