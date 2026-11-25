import XCTest
@testable import FleetKit

/// `intake.create`'s optional `allowNamedPaths`, and how the Mac's `named_paths_outside` refusal
/// reaches the phone (the connector's ack path keeps only the code).
final class NamedPathsWireTests: XCTestCase {
    private let id = UUID(), token = UUID(), project = UUID()

    private func object(_ command: FleetCommand) throws -> [String: Any] {
        let data = try JSONEncoder().encode(ClientFrame.cmd(cid: 1, command))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testTheFlagIsOmittedWhenFalseSoAnOlderMacSeesTheFrameItAlwaysDid() throws {
        let json = try object(.intakeCreate(id: id, token: token, project: project, intent: "x"))
        XCTAssertEqual(Set(json.keys), ["t", "cid", "op", "id", "token", "project", "intent"])
    }

    func testTheFlagRoundTripsWhenTrue() throws {
        let command = FleetCommand.intakeCreate(id: id, token: token, project: project, intent: "x", allowNamedPaths: true)
        XCTAssertEqual(try object(command)["allowNamedPaths"] as? Bool, true)
        let data = try JSONEncoder().encode(ClientFrame.cmd(cid: 1, command))
        guard case .cmd(_, let decoded) = try JSONDecoder().decode(ClientFrame.self, from: data),
              case .intakeCreate(_, _, _, let intent, let allow) = decoded else { return XCTFail("not an intake.create") }
        XCTAssertEqual(intent, "x")
        XCTAssertTrue(allow)
    }

    func testAFrameFromAPhoneThatNeverSendsItDecodesAsNotAllowed() throws {
        let json = #"{"t":"cmd","cid":4,"op":"intake.create","id":"\#(id)","token":"\#(token)","project":"\#(project)","intent":"x"}"#
        guard case .cmd(_, let decoded) = try JSONDecoder().decode(ClientFrame.self, from: Data(json.utf8)),
              case .intakeCreate(_, _, _, _, let allow) = decoded else { return XCTFail("not an intake.create") }
        XCTAssertFalse(allow)
    }

    // MARK: - The refusal

    private let message = """
        This request names files outside the project that planning cannot read:
          /Users/me/Quarry/the-plan-tools/history/CONTEXT.md
          /Users/me/notes
        Resubmit with --allow-named-paths to let planning read these paths read-only.
        """

    func testTheConnectorCarriesTheMacsSentenceOnTheCodeAndThePhoneReadsThePathsBack() {
        let carried = NamedPathsRefusal.carried(code: "named_paths_outside", message: message)
        XCTAssertEqual(NamedPathsRefusal.paths(in: carried),
                       ["/Users/me/Quarry/the-plan-tools/history/CONTEXT.md", "/Users/me/notes"])
    }

    func testAnyOtherCodeIsLeftAlone() {
        XCTAssertEqual(NamedPathsRefusal.carried(code: "empty_intent", message: "words"), "empty_intent")
        XCTAssertNil(NamedPathsRefusal.paths(in: "empty_intent"))
        XCTAssertEqual(NamedPathsRefusal.carried(code: "named_paths_outside", message: nil), "named_paths_outside")
        XCTAssertEqual(NamedPathsRefusal.paths(in: "named_paths_outside"), [], "a Mac that sent no sentence still refused this way")
    }
}
