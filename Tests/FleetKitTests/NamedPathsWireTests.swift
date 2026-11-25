import XCTest
@testable import FleetKit

/// `intake.create`'s optional `allowedNamedPaths` list, and how the Mac's `named_paths_outside` refusal
/// reaches the phone (the connector's ack path keeps only the code).
final class NamedPathsWireTests: XCTestCase {
    private let id = UUID(), token = UUID(), project = UUID()

    private func object(_ command: FleetCommand) throws -> [String: Any] {
        let data = try JSONEncoder().encode(ClientFrame.cmd(cid: 1, command))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testTheListIsOmittedWhenNilSoAnOlderMacSeesTheFrameItAlwaysDid() throws {
        let json = try object(.intakeCreate(id: id, token: token, project: project, intent: "x"))
        XCTAssertEqual(Set(json.keys), ["t", "cid", "op", "id", "token", "project", "intent"])
    }

    func testTheApprovedListRoundTrips() throws {
        let command = FleetCommand.intakeCreate(id: id, token: token, project: project, intent: "x", allowedNamedPaths: ["/a/one.md", "/b"])
        XCTAssertEqual(try object(command)["allowedNamedPaths"] as? [String], ["/a/one.md", "/b"])
        let data = try JSONEncoder().encode(ClientFrame.cmd(cid: 1, command))
        guard case .cmd(_, let decoded) = try JSONDecoder().decode(ClientFrame.self, from: data),
              case .intakeCreate(_, _, _, let intent, let allowed) = decoded else { return XCTFail("not an intake.create") }
        XCTAssertEqual(intent, "x")
        XCTAssertEqual(allowed, ["/a/one.md", "/b"])
    }

    func testAnEmptyListIsStillAListAndAFrameWithoutOneDecodesAsNil() throws {
        let empty = try object(.intakeCreate(id: id, token: token, project: project, intent: "x", allowedNamedPaths: []))
        XCTAssertEqual(empty["allowedNamedPaths"] as? [String], [])
        let json = #"{"t":"cmd","cid":4,"op":"intake.create","id":"\#(id)","token":"\#(token)","project":"\#(project)","intent":"x"}"#
        guard case .cmd(_, let decoded) = try JSONDecoder().decode(ClientFrame.self, from: Data(json.utf8)),
              case .intakeCreate(_, _, _, _, let allowed) = decoded else { return XCTFail("not an intake.create") }
        XCTAssertNil(allowed)
    }

    func testTheNamedPathsCapabilityIsClaimed() {
        XCTAssertTrue(FleetCapability.supported.contains(FleetCapability.namedPaths))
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

    /// The Mac's current wording: the sentence, then the paths as a JSON array on the last line.
    private let jsonMessage = """
        This request names files outside the project that planning cannot read:
          /Users/me/a b/CONTEXT.md
        Resubmit with --allow-named-paths to let planning read these paths read-only.
        paths: ["/Users/me/a b/CONTEXT.md"," /odd name ","/x"]
        """

    func testThePathsComeFromTheMachineReadableLineWhateverTheyHoldAndTheSentenceDropsIt() {
        let carried = NamedPathsRefusal.carried(code: "named_paths_outside", message: jsonMessage)
        XCTAssertEqual(NamedPathsRefusal.paths(in: carried), ["/Users/me/a b/CONTEXT.md", " /odd name ", "/x"])
        XCTAssertEqual(NamedPathsRefusal.paths(inMessage: jsonMessage), ["/Users/me/a b/CONTEXT.md", " /odd name ", "/x"])
        XCTAssertFalse(NamedPathsRefusal.sentence(ofMessage: jsonMessage).contains("paths: ["))
    }

    func testDeniedAndUncheckedRefusalsCarryTheirSentenceButOfferNoGrant() {
        let message = "This request names paths that are never shared with planning:\n  /h/.ssh: it is your SSH keys\npaths: [\"/h/.ssh\"]"
        let carried = NamedPathsRefusal.carried(code: "named_path_denied", message: message)
        XCTAssertNil(NamedPathsRefusal.paths(in: carried), "no allow button")
        XCTAssertEqual(NamedPathsRefusal.sentence(in: carried), "This request names paths that are never shared with planning:\n  /h/.ssh: it is your SSH keys")
        XCTAssertNotNil(NamedPathsRefusal.sentence(in: NamedPathsRefusal.carried(code: "named_path_unchecked", message: message)))
    }

    func testAnyOtherCodeIsLeftAlone() {
        XCTAssertEqual(NamedPathsRefusal.carried(code: "empty_intent", message: "words"), "empty_intent")
        XCTAssertNil(NamedPathsRefusal.paths(in: "empty_intent"))
        XCTAssertEqual(NamedPathsRefusal.carried(code: "named_paths_outside", message: nil), "named_paths_outside")
        XCTAssertEqual(NamedPathsRefusal.paths(in: "named_paths_outside"), [], "a Mac that sent no sentence still refused this way")
    }
}
