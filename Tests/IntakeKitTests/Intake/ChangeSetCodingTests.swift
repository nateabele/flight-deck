import XCTest
import IntakeKit

final class ChangeSetCodingTests: XCTestCase {
    private func fixture() throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "changeset-all-ops", withExtension: "json", subdirectory: "Fixtures/Intake"))
        return try Data(contentsOf: url)
    }

    func testDecodesEveryOpKind() throws {
        let cs = try ChangeSet.decode(try fixture())
        XCTAssertEqual(cs.ops.count, 5)
        XCTAssertEqual(cs.ops[1], .addEdge(from: .new("n1"), to: .existing("br-42"), kind: .blocks))
        guard case .editBead(let id, let set, let pre, let delivery) = cs.ops[2] else { return XCTFail() }
        XCTAssertEqual(id, "br-17")
        XCTAssertEqual(set.acceptance, "new ac")
        XCTAssertEqual(pre, Precondition(status: "in_progress", assignee: "BlueFalcon"))
        XCTAssertEqual(delivery?.rating, .scopeChange)
    }

    func testRoundTrips() throws {
        let cs = try ChangeSet.decode(try fixture())
        XCTAssertEqual(try ChangeSet.decode(try cs.encoded()), cs)
    }

    private let open = Precondition(status: "open", assignee: nil)

    func testEstimateRoundTripsOnCreateFollowUpAndEdit() throws {
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "n1", title: "t", description: "d", estimateMinutes: 25)),
            .followUp(tempId: "n2", of: "fd-1", title: "f", description: "d", pre: open, estimateMinutes: 10),
            .editBead(id: "fd-2", set: FieldSet(estimateMinutes: 40), pre: open, delivery: nil),
        ])
        let back = try ChangeSet.decode(try cs.encoded())
        XCTAssertEqual(back, cs)
        guard case .createBead(let b) = back.ops[0], case .followUp(_, _, _, _, _, let f) = back.ops[1],
              case .editBead(_, let set, _, _) = back.ops[2] else { return XCTFail("shape") }
        XCTAssertEqual([b.estimateMinutes, f, set.estimateMinutes], [25, 10, 40])
    }

    func testAnOpWithoutEstimateDecodesAsNil() throws {
        let json = #"""
        {"graphObservedAt":"2026-09-26T20:00:00Z","ops":[
          {"op":"createTask","tempId":"n1","title":"t","description":"d"},
          {"op":"followUp","tempId":"n2","of":"fd-1","title":"f","description":"d","pre":{"status":"open","assignee":null}},
          {"op":"editTask","id":"fd-2","set":{"title":"x"},"pre":{"status":"open","assignee":null}}]}
        """#
        let cs = try ChangeSet.decode(Data(json.utf8))
        guard case .createBead(let b) = cs.ops[0], case .followUp(_, _, _, _, _, let f) = cs.ops[1],
              case .editBead(_, let set, _, _) = cs.ops[2] else { return XCTFail("shape") }
        XCTAssertNil(b.estimateMinutes)
        XCTAssertNil(f)
        XCTAssertNil(set.estimateMinutes)
    }

    func testANilEstimateIsNotEncoded() throws {
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "n1", title: "t", description: "d")),
            .followUp(tempId: "n2", of: "fd-1", title: "f", description: "d", pre: open, estimateMinutes: nil),
            .editBead(id: "fd-2", set: FieldSet(title: "x"), pre: open, delivery: nil),
        ])
        XCTAssertFalse(String(decoding: try cs.encoded(), as: UTF8.self).contains("estimateMinutes"))
    }

    // MARK: - Needs

    private func createOp(need: String) throws -> NewBead {
        let json = #"{"graphObservedAt":"2026-09-26T20:00:00Z","ops":[{"op":"createTask","tempId":"n1","title":"t","description":"d","need":\#(need)}]}"#
        guard case .createBead(let b) = try ChangeSet.decode(Data(json.utf8)).ops[0] else { throw XCTSkip("shape") }
        return b
    }

    func testNeedRoundTrips() throws {
        let need = Need(kind: .credential, source: .inferred, evidence: "calls the Stripe API",
                        probe: .command("stripe whoami", timeoutSeconds: 20),
                        anyOf: [NeedAlternative(label: "env", probe: .env("STRIPE_KEY"))],
                        met: NeedResolution(reason: "pasted", at: Date(timeIntervalSince1970: 100)))
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "n1", title: "Stripe key", description: "d", labels: need.labels, need: need)),
        ])
        let back = try ChangeSet.decode(try cs.encoded())
        XCTAssertEqual(back, cs)
        guard case .createBead(let b) = back.ops[0] else { return XCTFail("shape") }
        XCTAssertEqual(b.need, need)
        XCTAssertTrue(b.isNeed)
    }

    func testOldBytesUnchanged() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "changeset-all-ops-encoded", withExtension: "json", subdirectory: "Fixtures/Intake"))
        XCTAssertEqual(try ChangeSet.decode(try fixture()).encoded(), try Data(contentsOf: url))
        let plain = NewBead(tempId: "n1", title: "t", description: "d")
        XCTAssertNil(plain.need)
        XCTAssertFalse(plain.isNeed)
    }

    func testANullNeedDecodesAsNil() throws {
        let b = try createOp(need: "null")
        XCTAssertNil(b.need)
        XCTAssertFalse(b.isNeed)
    }

    func testAStrictModeNeedWithNullOptionalsDecodes() throws {
        let b = try createOp(need: #"{"kind":"approval","source":"declared","evidence":null,"probe":null,"any_of":null}"#)
        XCTAssertEqual(b.need, Need(kind: .approval, source: .declared))
        XCTAssertNil(b.need?.met)
    }

    func testAProbeWithNullEnvAndCommandDecodesAsNoProbe() throws {
        let nullProbe = #"{"env":null,"command":null,"timeout_s":null}"#
        let b = try createOp(need: #"{"kind":"credential","source":"blocked","evidence":"e","probe":\#(nullProbe),"any_of":[{"label":"a","probe":\#(nullProbe)}]}"#)
        XCTAssertNil(b.need?.probe)
        XCTAssertEqual(b.need?.anyOf, [NeedAlternative(label: "a")])
    }

    func testAStrictModeCommandProbeDecodes() throws {
        let b = try createOp(need: #"{"kind":"infra","source":"declared","evidence":null,"probe":{"env":null,"command":"true","timeout_s":5},"any_of":null}"#)
        XCTAssertEqual(b.need?.probe, .command("true", timeoutSeconds: 5))
    }

    func testUnknownOpIsAnError() {
        let data = Data(#"{"graphObservedAt":"2026-09-26T20:00:00Z","ops":[{"op":"deleteEverything"}]}"#.utf8)
        XCTAssertThrowsError(try ChangeSet.decode(data))
    }

    func testBeadRefStringForm() throws {
        XCTAssertEqual(BeadRef(parsing: "new:n3"), .new("n3"))
        XCTAssertEqual(BeadRef(parsing: "br-3"), .existing("br-3"))
        XCTAssertEqual(BeadRef.new("n3").wireValue, "new:n3")
    }

    func testIntakeJSONRoundTripWithFractionalSeconds() throws {
        // Date with fractional seconds must round-trip exactly after rounding to milliseconds.
        // Intake.init rounds to millisecond precision to match ISO8601 formatter precision.
        let dateWithSubMs = Date(timeIntervalSince1970: 1000.1234567)
        var intake = Intake(projectPath: "/p", intent: "test", createdAt: dateWithSubMs)
        intake.state = .review
        let encoded = try IntakeJSON.encoder.encode(intake)
        let decoded = try IntakeJSON.decoder.decode(Intake.self, from: encoded)
        // After rounding to milliseconds in init, dates should match exactly
        XCTAssertEqual(decoded.createdAt, intake.createdAt)
        XCTAssertEqual(decoded, intake)
    }

    func testIntakeJSONDecodesNoFractionTimestamps() throws {
        // Task 5 fixtures and agents emit dates without fractional seconds (e.g., 2026-09-26T20:00:00Z).
        // These must still decode successfully.
        let json = """
        {
          "id": "12345678-1234-5678-1234-567812345678",
          "projectPath": "/p",
          "intent": "test",
          "createdAt": "2026-09-26T20:00:00Z",
          "state": "triaging",
          "exchanges": [],
          "ratingOverrides": {},
          "droppedOps": [],
          "confirmedDrift": []
        }
        """.data(using: .utf8)!
        let decoded = try IntakeJSON.decoder.decode(Intake.self, from: json)
        XCTAssertEqual(decoded.intent, "test")
        XCTAssertEqual(decoded.state, .triaging)
    }
}
