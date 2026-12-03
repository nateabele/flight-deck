import FleetKit
import XCTest
@testable import FlightDeck

/// The phone composer's command list: built-ins by hand, skills from the transcript's own
/// `skill_listing` record.
final class SlashCommandCatalogTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SlashCommandCatalogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The shape claude writes (2.1.335), trimmed to three skills.
    private func listing(_ names: [String]) -> String {
        let content = names.map { "- \($0): Does \($0). Use when asked." }.joined(separator: "\\n")
        let quoted = names.map { "\"\($0)\"" }.joined(separator: ",")
        return #"{"type":"attachment","attachment":{"type":"skill_listing","skillCount":\#(names.count),"isInitial":true,"names":[\#(quoted)],"content":"\#(content)"}}"#
    }

    private func write(_ lines: [String]) throws -> URL {
        let url = directory.appendingPathComponent("t.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testSkillsComeFromTheListingWithTheirFirstSentence() throws {
        let url = try write([
            #"{"type":"user","message":{"role":"user","content":"hi"}}"#,
            listing(["closeout", "codex:rescue"]),
        ])
        let skills = SlashCommandCatalog().skills(in: url)
        XCTAssertEqual(skills.map(\.name), ["closeout", "codex:rescue"])
        XCTAssertEqual(skills.map(\.summary), ["Does closeout", "Does codex:rescue"])
        XCTAssertEqual(Set(skills.map(\.source)), [WireSlashCommand.skill])
    }

    /// The last listing wins, and a second ask reads only what was appended since the first.
    func testTheLatestListingWinsAcrossAppends() throws {
        let url = try write([listing(["a"])])
        let catalog = SlashCommandCatalog()
        XCTAssertEqual(catalog.skills(in: url).map(\.name), ["a"])

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((listing(["b", "c"]) + "\n").utf8))
        try handle.close()
        XCTAssertEqual(catalog.skills(in: url).map(\.name), ["b", "c"])

        // Appending something else keeps what was found.
        let more = try FileHandle(forWritingTo: url)
        try more.seekToEnd()
        try more.write(contentsOf: Data((#"{"type":"user","message":{"content":"x"}}"# + "\n").utf8))
        try more.close()
        XCTAssertEqual(catalog.skills(in: url).map(\.name), ["b", "c"])
    }

    /// A listing quoted inside a tool result is escaped, and is not the agent's listing.
    func testAQuotedListingIsNotOne() throws {
        let quoted = #"{"type":"user","message":{"content":[{"type":"tool_result","content":"{\"type\":\"skill_listing\",\"names\":[\"evil\"]}"}]}}"#
        let url = try write([quoted])
        XCTAssertEqual(SlashCommandCatalog().skills(in: url), [])
    }

    /// Claude gets its built-ins, then skills, without repeating a name a built-in has.
    func testClaudeGetsBuiltinsThenSkillsWithoutDuplicates() throws {
        let url = try write([listing(["compact", "closeout"])])
        let commands = SlashCommandCatalog().commands(for: .claude, transcript: url)
        XCTAssertEqual(commands.filter { $0.name == "compact" }.count, 1)
        XCTAssertEqual(commands.first?.name, "compact")
        XCTAssertEqual(commands.last?.name, "closeout")
    }

    /// No transcript yet (a tab before its first turn), and agents with no listing.
    func testBuiltinsAloneWithoutATranscript() {
        let catalog = SlashCommandCatalog()
        XCTAssertEqual(catalog.commands(for: .claude, transcript: nil), SlashCommandCatalog.claudeBuiltins)
        XCTAssertEqual(catalog.commands(for: .codex, transcript: nil), SlashCommandCatalog.codexBuiltins)
        XCTAssertEqual(catalog.commands(for: .opencode, transcript: nil), [])
    }

    /// A partial last line (claude mid-write) is left for the next ask.
    func testAPartialLastLineIsLeftForLater() throws {
        let url = directory.appendingPathComponent("p.jsonl")
        let line = listing(["late"])
        try String(line.prefix(40)).write(to: url, atomically: true, encoding: .utf8)
        let catalog = SlashCommandCatalog()
        XCTAssertEqual(catalog.skills(in: url), [])
        try (line + "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(catalog.skills(in: url).map(\.name), ["late"])
    }
}
