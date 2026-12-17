import FleetKit
import XCTest
@testable import FlightDeck

/// `scripts/voice-turn.sh` turns a one-shot marker into voice context for one turn. Each test
/// runs the shipped script from a plugin root with a space in its path, as production does.
final class VoiceTurnHookTests: XCTestCase {
    private var staged: [URL] = []

    override func tearDownWithError() throws {
        for url in staged { try? FileManager.default.removeItem(at: url) }
        staged.removeAll()
    }

    func testPrintsTextOnceForUserPromptSubmit() throws {
        let plugin = try stagedPlugin()
        let dir = try eventDirectory()
        let tab = UUID()
        plant(.init(event: .userPromptSubmit, token: UUID(), writtenAt: Date()), tab: tab, in: dir)
        let text = try String(contentsOf: plugin.appendingPathComponent("context/voice-turn.md"), encoding: .utf8)

        let first = try run(plugin: plugin, payload: #"{"hook_event_name":"UserPromptSubmit"}"#,
                            eventDir: dir, session: tab.uuidString)
        XCTAssertEqual(first, text, "the file text, verbatim")
        XCTAssertTrue(text.hasPrefix("[VOICE TURN"))
        let second = try run(plugin: plugin, payload: #"{"hook_event_name":"UserPromptSubmit"}"#,
                             eventDir: dir, session: tab.uuidString)
        XCTAssertEqual(second, "", "the marker is one-shot")
    }

    /// A marker whose own prompt fired no hook must not condition a prompt typed at the desk.
    func testPrintsNothingForAStaleUserPromptMarker() throws {
        let plugin = try stagedPlugin()
        let dir = try eventDirectory()
        let tab = UUID()
        plant(.init(event: .userPromptSubmit, token: UUID(), writtenAt: Date().addingTimeInterval(-120)), tab: tab, in: dir)
        XCTAssertEqual(try run(plugin: plugin, payload: #"{"hook_event_name":"UserPromptSubmit"}"#,
                               eventDir: dir, session: tab.uuidString), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path))
    }

    func testPrintsAdditionalContextJSONForMatchingPostToolUse() throws {
        let plugin = try stagedPlugin()
        let dir = try eventDirectory()
        let tab = UUID()
        plant(.init(event: .postToolUse, toolUseID: "toolu_7", token: UUID(), writtenAt: Date()), tab: tab, in: dir)
        let text = try String(contentsOf: plugin.appendingPathComponent("context/voice-turn.md"), encoding: .utf8)

        let other = try run(plugin: plugin, payload: #"{"hook_event_name":"PostToolUse","tool_use_id":"toolu_8"}"#,
                            eventDir: dir, session: tab.uuidString)
        XCTAssertEqual(other, "", "a different tool call leaves the marker")
        let match = try run(plugin: plugin, payload: #"{"hook_event_name":"PostToolUse","tool_use_id":"toolu_7"}"#,
                            eventDir: dir, session: tab.uuidString)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(match.utf8)) as? [String: Any])
        let specific = try XCTUnwrap(obj["hookSpecificOutput"] as? [String: Any])
        XCTAssertEqual(specific["hookEventName"] as? String, "PostToolUse")
        XCTAssertEqual(specific["additionalContext"] as? String, text)
        XCTAssertEqual(obj.count, 1)
        let again = try run(plugin: plugin, payload: #"{"hook_event_name":"PostToolUse","tool_use_id":"toolu_7"}"#,
                            eventDir: dir, session: tab.uuidString)
        XCTAssertEqual(again, "")
    }

    func testSilentWithoutEventDirOrSessionID() throws {
        let plugin = try stagedPlugin()
        let dir = try eventDirectory()
        let tab = UUID()
        plant(.init(event: .userPromptSubmit, token: UUID(), writtenAt: Date()), tab: tab, in: dir)
        let payload = #"{"hook_event_name":"UserPromptSubmit"}"#
        XCTAssertEqual(try run(plugin: plugin, payload: payload, eventDir: nil, session: tab.uuidString), "")
        XCTAssertEqual(try run(plugin: plugin, payload: payload, eventDir: dir, session: nil), "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: VoiceTurnMarkers.url(tab: tab, eventDirectory: dir).path),
                      "neither run touched the marker")
    }

    func testOlderCLIExitingTwoStillExitsZeroAndPrintsNothing() throws {
        let plugin = try stagedPlugin()
        let dir = try eventDirectory()
        let stubDir = try scratch("old-cli")
        let old = stubDir.appendingPathComponent("flightdeck")
        try "#!/bin/bash\necho 'flightdeck: unknown command' >&2\nexit 2\n".write(to: old, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: old.path)
        for cliPath in [old.path, stubDir.appendingPathComponent("missing").path] {
            let out = try run(plugin: plugin, payload: #"{"hook_event_name":"UserPromptSubmit"}"#,
                              eventDir: dir, session: UUID().uuidString, cliPath: cliPath)
            XCTAssertEqual(out, "")
        }
    }

    // MARK: - Helpers

    private func cli() throws -> String {
        let url = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MacOS/flightdeck")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path), "the app must embed the CLI at \(url.path)")
        return url.path
    }

    private func scratch(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        staged.append(url)
        return url
    }

    private func eventDirectory() throws -> URL { try scratch("events") }

    /// A copy of the bundled plugin under `Flight Deck.app`, so an unquoted path would fail.
    private func stagedPlugin() throws -> URL {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ClaudePlugin", withExtension: nil))
        let root = try scratch("plugin").appendingPathComponent("Flight Deck.app", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: root)
        return root
    }

    private func plant(_ marker: VoiceTurnMarker, tab: UUID, in dir: URL) {
        XCTAssertTrue(VoiceTurnMarkers.write(marker, tab: tab, eventDirectory: dir))
    }

    /// Runs the script the way hooks.json does, through `bash -c` with the path quoted, and
    /// returns stdout. The hook must exit 0 whatever happens.
    private func run(plugin: URL, payload: String, eventDir: URL?, session: String?,
                     cliPath: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "\"${CLAUDE_PLUGIN_ROOT}/scripts/voice-turn.sh\""
            .replacingOccurrences(of: "${CLAUDE_PLUGIN_ROOT}", with: plugin.path)]
        var env = ["PATH": "/usr/bin:/bin", "CLAUDE_PLUGIN_ROOT": plugin.path,
                   "FLIGHTDECK_CLI": try cliPath ?? cli()]
        if let eventDir { env["FLIGHT_DECK_EVENT_DIR"] = eventDir.path }
        if let session { env["FLIGHT_DECK_SESSION_ID"] = session }
        process.environment = env
        let input = Pipe()
        let out = Pipe()
        process.standardInput = input
        process.standardOutput = out
        try process.run()
        input.fileHandleForWriting.write(Data(payload.utf8))
        input.fileHandleForWriting.closeFile()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "a hook that exits non-zero blocks the agent")
        return String(decoding: data, as: UTF8.self)
    }
}
