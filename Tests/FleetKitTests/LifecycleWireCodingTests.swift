import XCTest
@testable import FleetKit

/// `intake.discard`, `intake.archive`, `intake.unarchive` and `project.flightControl`: the bytes,
/// since an op this build cannot decode ends the socket.
final class LifecycleWireCodingTests: XCTestCase {
    private let intake = UUID(), token = UUID(), project = UUID()

    private func roundTrip(_ command: FleetCommand, op: String, keys: Set<String>,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try JSONEncoder().encode(command)
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: data), command, file: file, line: line)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["op"] as? String, op, file: file, line: line)
        XCTAssertEqual(Set(json.keys), keys, file: file, line: line)
    }

    func testIntakeLifecycleOpsRoundTrip() throws {
        try roundTrip(.intakeDiscard(id: intake, token: token), op: "intake.discard", keys: ["op", "id", "token"])
        try roundTrip(.intakeArchive(id: intake, token: token), op: "intake.archive", keys: ["op", "id", "token"])
        try roundTrip(.intakeArchive(id: intake, token: token, stopRunning: true), op: "intake.archive",
                      keys: ["op", "id", "token", "stop"])
        try roundTrip(.intakeUnarchive(id: intake, token: token), op: "intake.unarchive", keys: ["op", "id", "token"])
    }

    /// `stop` is additive: an archive without it (any build before it) is "do not stop a round".
    func testArchiveWithoutTheStopKeyDecodesAsNotStopping() throws {
        let data = Data(#"{"op":"intake.archive","id":"\#(intake.uuidString)","token":"\#(token.uuidString)"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(FleetCommand.self, from: data), .intakeArchive(id: intake, token: token))
    }

    func testArchivedIntakesRequestAndReplyRoundTrip() throws {
        let request = ClientFrame.req(cid: 3, .intakeArchived(project: project))
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(ClientFrame.self, from: data), request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["op"] as? String, "intake.archived")
        XCTAssertEqual(Set(json.keys), ["t", "cid", "op", "project"])

        let rows = [WireArchivedIntake(id: intake, title: "Plan", state: "released", archivedAt: Date(timeIntervalSince1970: 1_800_000_000)),
                    WireArchivedIntake(id: UUID(), title: "Other", state: "review", archivedAt: nil)]
        let frame = ServerFrame.archivedIntakes(cid: 3, rows)
        let reply = try JSONEncoder().encode(frame)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: reply), frame)
        XCTAssertEqual(frame.correlationID, 3)
        XCTAssertFalse(frame.continuesStream)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        XCTAssertEqual(object["t"] as? String, "archivedIntakes")
    }

    func testFlightControlRoundTripsBothWays() throws {
        for enabled in [true, false] {
            try roundTrip(.setFlightControl(project: project, enabled: enabled), op: "project.flightControl",
                          keys: ["op", "project", "enabled"])
        }
    }

    func testTheFramesDecodeFromTheirDocumentedJSON() throws {
        let frame = Data(#"{"t":"cmd","cid":4,"op":"project.flightControl","project":"\#(project.uuidString)","enabled":true}"#.utf8)
        guard case .cmd(let cid, let command) = try JSONDecoder().decode(ClientFrame.self, from: frame) else {
            return XCTFail("not a command frame")
        }
        XCTAssertEqual(cid, 4)
        XCTAssertEqual(command, .setFlightControl(project: project, enabled: true))
    }

    /// An `enabled` that is missing is not guessed at: turning Flight Control on or off by default
    /// would be worse than ending the frame.
    func testFlightControlWithoutEnabledDoesNotDecode() {
        let data = Data(#"{"op":"project.flightControl","project":"\#(project.uuidString)"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(FleetCommand.self, from: data))
    }
}
