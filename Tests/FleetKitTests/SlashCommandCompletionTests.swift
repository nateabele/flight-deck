import XCTest
@testable import FleetKit

/// What the phone composer offers while a command is being typed.
final class SlashCommandCompletionTests: XCTestCase {
    private let commands: [WireSlashCommand] = [
        .init(name: "compact", summary: "Summarize"),
        .init(name: "clear", summary: "Start over"),
        .init(name: "rename", summary: "Rename this session"),
        .init(name: "closeout", summary: "Wrap up", source: WireSlashCommand.skill),
        .init(name: "codex:rescue", summary: "Hand off", source: WireSlashCommand.skill),
        .init(name: "reload-skills", summary: "Reload"),
        .init(name: "superpowers:brainstorming", source: WireSlashCommand.skill),
    ]

    private func names(_ draft: String) -> [String] {
        SlashCommandCompletion.matches(for: draft, in: commands).map(\.name)
    }

    func testOnlyACommandStillBeingNamedHasAQuery() {
        XCTAssertEqual(SlashCommandCompletion.query(in: "/re"), "re")
        XCTAssertEqual(SlashCommandCompletion.query(in: "/"), "")
        XCTAssertEqual(SlashCommandCompletion.query(in: "  /re"), "re", "leading spaces are not the reader's intent")
        XCTAssertNil(SlashCommandCompletion.query(in: "/rename Phone"), "past the name: arguments")
        XCTAssertNil(SlashCommandCompletion.query(in: "/rename "))
        XCTAssertNil(SlashCommandCompletion.query(in: "please /rename"))
        XCTAssertNil(SlashCommandCompletion.query(in: ""))
    }

    func testAPrefixMatchesAndBuiltinsComeFirst() {
        XCTAssertEqual(names("/c"), ["clear", "compact", "closeout", "codex:rescue"])
        XCTAssertEqual(names("/CL"), ["clear", "closeout"], "case is ignored")
    }

    /// `rescue` finds `codex:rescue`, ahead of a name that merely contains the letters.
    func testANamespacedNameMatchesOnItsSecondHalf() {
        XCTAssertEqual(names("/rescue"), ["codex:rescue"])
        XCTAssertEqual(names("/brain"), ["superpowers:brainstorming"])
    }

    func testContainsComesAfterPrefix() {
        XCTAssertEqual(names("/re"), ["reload-skills", "rename", "codex:rescue"])
        XCTAssertEqual(names("/skill"), ["reload-skills"])
    }

    /// The whole name typed, and nothing else like it: the list would only repeat it.
    func testAnExactOnlyMatchOffersNothing() {
        XCTAssertEqual(names("/rename"), [])
        XCTAssertEqual(names("/clear"), [], "one exact match and no other")
    }

    func testABareSlashListsBuiltinsFirstAndCaps() {
        let listed = names("/")
        XCTAssertEqual(listed.count, SlashCommandCompletion.maxRows)
        XCTAssertEqual(Array(listed.prefix(4)), ["clear", "compact", "reload-skills", "rename"])
    }

    func testNothingMatchesNothing() {
        XCTAssertEqual(names("/zzz"), [])
        XCTAssertEqual(names("hello"), [])
        XCTAssertEqual(SlashCommandCompletion.matches(for: "/c", in: []), [])
    }

    func testChoosingLeavesASpaceForArguments() {
        XCTAssertEqual(SlashCommandCompletion.completing(commands[2]), "/rename ")
    }

    // MARK: Wire

    func testTheRequestAndReplyRoundTrip() throws {
        let session = UUID()
        let request = FleetRequest.slashCommands(session: session)
        let data = try JSONEncoder().encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["op"] as? String, "session.commands")
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: data), request)

        let frame = ServerFrame.slashCommands(cid: 7, commands)
        let back = try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame))
        XCTAssertEqual(back, frame)
        XCTAssertEqual(back.correlationID, 7)
    }

    /// Only the name is required: a Mac sending less still gives the phone a list.
    func testACommandDecodesFromItsNameAlone() throws {
        let command = try JSONDecoder().decode(WireSlashCommand.self, from: Data(#"{"name":"x"}"#.utf8))
        XCTAssertEqual(command, WireSlashCommand(name: "x", summary: "", source: WireSlashCommand.builtin))
    }
}
