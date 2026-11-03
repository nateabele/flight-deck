import XCTest
@testable import FlightDeck

/// Flight Deck's skills and session-start orientation, as each non-claude agent receives them.
final class AgentOrientationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentOrientationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func plugin() throws -> URL {
        try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
    }

    // MARK: - The text

    func testTheBundledOrientationIsShortAndNamesTheIndexByItsOwnCommand() throws {
        let text = try XCTUnwrap(AgentOrientation.text(root: try plugin()))
        XCTAssertTrue(text.hasPrefix("You are running in a Flight Deck tab."))
        XCTAssertTrue(text.contains("flightdeck index"))
        XCTAssertFalse(text.lowercased().contains("qartez"))
        XCTAssertLessThanOrEqual(text.split(separator: "\n").count, 8, "it is read at every session start")
    }

    func testTheMaterializedCopyWinsOnlyWhenItCarriesTheOrientation() throws {
        let empty = root.appendingPathComponent("materialized", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertEqual(AgentOrientation.root(bundle: Bundle(for: Self.self), materialized: empty), try plugin())

        let context = empty.appendingPathComponent(AgentOrientation.contextPath)
        try FileManager.default.createDirectory(at: context.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("copy".utf8).write(to: context)
        XCTAssertEqual(AgentOrientation.root(bundle: Bundle(for: Self.self), materialized: empty), empty)
    }

    // MARK: - OpenCode

    private func decode(_ json: String?) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(json).utf8)) as? [String: Any])
    }

    func testOpenCodeGetsTheSkillsFolderAndTheOrientationFile() throws {
        let object = try decode(AgentOrientation.openCodeConfigContent(existing: nil, root: URL(fileURLWithPath: "/fd/plugin")))
        XCTAssertEqual((object["skills"] as? [String: Any])?["paths"] as? [String], ["/fd/plugin/skills"])
        XCTAssertEqual(object["instructions"] as? [String], ["/fd/plugin/context/session-start.md"])
    }

    func testOpenCodeKeepsWhatTheUsersOwnInlineConfigSaid() throws {
        let existing = #"{"model":"ollama/qwen","instructions":["mine.md"],"skills":{"paths":["/mine"],"urls":["https://x"]}}"#
        let object = try decode(AgentOrientation.openCodeConfigContent(existing: existing, root: URL(fileURLWithPath: "/fd/plugin")))
        XCTAssertEqual(object["model"] as? String, "ollama/qwen")
        XCTAssertEqual(object["instructions"] as? [String], ["mine.md", "/fd/plugin/context/session-start.md"])
        let skills = try XCTUnwrap(object["skills"] as? [String: Any])
        XCTAssertEqual(skills["paths"] as? [String], ["/mine", "/fd/plugin/skills"])
        XCTAssertEqual(skills["urls"] as? [String], ["https://x"])
    }

    func testOpenCodeAddsNothingTwiceAndLeavesConfigItCannotReadAlone() throws {
        let once = AgentOrientation.openCodeConfigContent(existing: nil, root: URL(fileURLWithPath: "/fd/plugin"))
        XCTAssertEqual(AgentOrientation.openCodeConfigContent(existing: once, root: URL(fileURLWithPath: "/fd/plugin")), once)
        XCTAssertEqual(AgentOrientation.openCodeConfigContent(existing: "not json", root: URL(fileURLWithPath: "/fd/plugin")), "not json")
    }

    // MARK: - agy

    func testTheAgyPluginInjectsTheTextOnlyInsideAFlightDeckTab() throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "line \"one\"\nline two", home: home), .installed)
        let folder = home.appendingPathComponent("config/plugins/flightdeck-orientation", isDirectory: true)

        let hooks = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("hooks.json"))) as? [String: Any])
        let start = try XCTUnwrap((hooks["flightdeck"] as? [String: Any])?["SessionStart"] as? [[String: Any]])
        XCTAssertEqual(start.first?["command"] as? String, "./session-start.sh")

        func run(_ environment: [String: String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "./session-start.sh"]
            process.currentDirectoryURL = folder
            process.environment = environment.merging(["PATH": "/usr/bin:/bin"]) { $1 }
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return String(decoding: data, as: UTF8.self)
        }

        XCTAssertEqual(try run([:]), "", "an agy outside Flight Deck hears nothing")
        let printed = try run(["FLIGHT_DECK_SESSION_ID": "ABC"])
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(printed.utf8)) as? [String: Any])
        let step = try XCTUnwrap((object["injectSteps"] as? [[String: Any]])?.first)
        XCTAssertEqual((step["systemMessage"] as? [String: Any])?["systemMessage"] as? String, "line \"one\"\nline two")
    }

    func testTheAgyPluginFollowsTheManagedFolderContract() throws {
        let home = root.appendingPathComponent("gemini", isDirectory: true)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v1", home: home), .installed)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v1", home: home), .current)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v2", home: home), .refreshed)

        let manifest = home.appendingPathComponent("config/plugins/flightdeck-orientation/plugin.json")
        try Data(#"{"name":"mine"}"#.utf8).write(to: manifest)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v3", home: home), .userEdited)
        XCTAssertEqual(try String(contentsOf: manifest, encoding: .utf8), #"{"name":"mine"}"#)

        try FileManager.default.removeItem(at: manifest)
        XCTAssertEqual(try AgyOrientation.installPlugin(text: "v3", home: home), .userDeleted)
    }
}
