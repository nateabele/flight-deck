import XCTest
import FleetKit

/// Visual blocks on the fleet wire (P2a V0): the projection's references, the capability flag
/// and the fetch op, as bytes. Pure FleetKit, nothing from the app. What the Mac does with the
/// op is `VisualStubRefusalTests`.
final class VisualWireCodingTests: XCTestCase {
    private let intake = UUID()

    private func object(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    static let ref = WireVisualRef(
        id: "pairing-handshake", revision: 3, kinds: ["diagram", "canvas"],
        alternates: [WireVisualAlternate(revision: 2, kind: "canvas", reason: "closer to the comp")],
        states: ["idle", "paired"], sizes: ["wide", "narrow"], aspect: 1.5,
        files: [WireVisualFile(path: "export/index.html", size: 120, sha256: "abc123")])

    // MARK: - Projection

    func testAVisualRefRoundTripsUnderTheSpecsNames() throws {
        XCTAssertEqual(try JSONDecoder().decode(WireVisualRef.self, from: JSONEncoder().encode(Self.ref)), Self.ref)
        XCTAssertEqual(Set(try object(Self.ref).keys), ["id", "revision", "kinds", "alternates", "states", "sizes", "aspect", "files"])
        XCTAssertEqual(Self.ref.id, "pairing-handshake", "Identifiable by the visual's id")
    }

    func testAVisualRefWithOnlyIdAndRevisionStillLoads() throws {
        let ref = try JSONDecoder().decode(WireVisualRef.self, from: Data(#"{"id":"x","revision":1}"#.utf8))
        XCTAssertEqual(ref, WireVisualRef(id: "x", revision: 1))
        XCTAssertNil(ref.files); XCTAssertNil(ref.sizes); XCTAssertNil(ref.aspect)
        XCTAssertEqual(Set(try object(ref).keys), ["id", "revision", "kinds", "alternates", "states"], "optionals are absent, never null")
    }

    /// An alternate carries the files the phone may fetch for it (V4b), additively: a payload from
    /// a Mac that predates the field still decodes, and writing one back adds no `files`.
    func testAnAlternateCarriesItsFilesAndAnOldPayloadStillDecodes() throws {
        let files = [WireVisualFile(path: "snapshot@default-wide.png", size: 9, sha256: "ab")]
        let alt = WireVisualAlternate(revision: 2, kind: "canvas", reason: "closer", files: files)
        XCTAssertEqual(try JSONDecoder().decode(WireVisualAlternate.self, from: JSONEncoder().encode(alt)), alt)
        XCTAssertEqual(Set(try object(alt).keys), ["revision", "kind", "reason", "files"])
        let old = try JSONDecoder().decode(WireVisualAlternate.self, from: Data(#"{"revision":2,"kind":"canvas"}"#.utf8))
        XCTAssertEqual(old, WireVisualAlternate(revision: 2, kind: "canvas"))
        XCTAssertNil(old.files)
        XCTAssertEqual(Set(try object(old).keys), ["revision", "kind"], "an absent field stays absent, never null")
        // A whole old ref, alternates included.
        let ref = try JSONDecoder().decode(WireVisualRef.self, from: Data(#"{"id":"x","revision":1,"alternates":[{"revision":2,"kind":"flow","reason":"r"}]}"#.utf8))
        XCTAssertEqual(ref.alternates.first?.files, nil)
        XCTAssertEqual(ref.alternates.first?.reason, "r")
    }

    /// The widths a size name draws at, in points: the Mac's table (`VisualSize.width`), which a
    /// hosted cross-check test pins to this copy.
    func testSizeNamesDrawAtTheMacsWidths() {
        XCTAssertEqual(VisualSizeWidth.width("phone"), 390)
        XCTAssertEqual(VisualSizeWidth.width("compact"), 390)
        XCTAssertEqual(VisualSizeWidth.width("tablet"), 768)
        XCTAssertEqual(VisualSizeWidth.width("Mac"), 1024)
        XCTAssertEqual(VisualSizeWidth.width("wide"), 1280)
        XCTAssertEqual(VisualSizeWidth.width("default"), 760)
        XCTAssertEqual(VisualSizeWidth.width("640"), 640)
        XCTAssertEqual(VisualSizeWidth.width("500x900"), 500)
        XCTAssertEqual(VisualSizeWidth.width("5"), 200, "clamped up")
        XCTAssertEqual(VisualSizeWidth.width("99999"), 2400, "clamped down")
        XCTAssertEqual(VisualSizeWidth.width("narrow"), 390, "the phone's width: the fixture's and the size switch's narrow")
        XCTAssertEqual(VisualSizeWidth.width("roomy"), 760, "not a name the Mac knows: the default")
    }

    /// An older Mac's plan has no `visuals`; it decodes as nil, and writing it back adds nothing.
    func testAnOldMacsPlanPayloadWithNoVisualsDecodes() throws {
        let old = ##"{"checkpoint":2,"roundName":"Draft","editsVersion":"e1","markdown":"# P","outline":[],"notes":[]}"##
        let plan = try JSONDecoder().decode(WireIntakePlan.self, from: Data(old.utf8))
        XCTAssertNil(plan.visuals)
        XCTAssertNil(plan.pendingDiffs, "added after pendingDiffs: the thread fields are untouched")
        XCTAssertNil(try object(plan)["visuals"], "absent, never null")
        XCTAssertNil(plan.archTasks)
        XCTAssertNil(try object(plan)["archTasks"], "absent, never null")
    }

    /// The tasks citing each architecture entry ride on the plan, so the phone's chips can show.
    func testAPlanCarriesTheTasksCitingEachArchitectureEntry() throws {
        let plan = WireIntakePlan(checkpoint: 2, roundName: "Draft", editsVersion: "e1", markdown: "# P",
                                  archTasks: ["src/a.mts#f": ["T-4", "T-6"]])
        XCTAssertEqual(try JSONDecoder().decode(WireIntakePlan.self, from: JSONEncoder().encode(plan)), plan)
        XCTAssertEqual(try object(plan)["archTasks"] as? [String: [String]], ["src/a.mts#f": ["T-4", "T-6"]])
    }

    func testAPlanCarriesItsVisuals() throws {
        let plan = WireIntakePlan(checkpoint: 2, roundName: "Draft", editsVersion: "e1", markdown: "# P",
                                  visuals: [Self.ref])
        XCTAssertEqual(try JSONDecoder().decode(WireIntakePlan.self, from: JSONEncoder().encode(plan)), plan)
        XCTAssertNotNil(try object(plan)["visuals"])
    }

    func testTheDetailsVisualsFlagIsOffByDefaultAndAbsentFromTheWire() throws {
        let detail = WireIntakeDetail(
            etag: "e", project: UUID(),
            summary: WireIntakeSummary(id: intake, title: "T", state: "shaping", needsAttention: false,
                                       createdAt: Date(timeIntervalSince1970: 0)),
            intent: "i", servedAt: Date(timeIntervalSince1970: 0))
        XCTAssertNil(detail.visuals)
        XCTAssertNil(try object(detail)["visuals"])
    }

    /// The architecture view's flag (plan architecture view §4): absent from an older Mac, which
    /// leaves an `fd-arch` fence a code block on the phone, and written back only when set.
    func testTheDetailsArchFlagIsAbsentFromAnOlderMacAndRoundTripsWhenSet() throws {
        let summary = WireIntakeSummary(id: intake, title: "T", state: "shaping", needsAttention: false,
                                        createdAt: Date(timeIntervalSince1970: 0))
        var detail = WireIntakeDetail(etag: "e", project: UUID(), summary: summary, intent: "i",
                                      servedAt: Date(timeIntervalSince1970: 0))
        XCTAssertNil(detail.arch)
        XCTAssertNil(try object(detail)["arch"], "absent, never null")
        detail = WireIntakeDetail(etag: "e", project: UUID(), summary: summary, intent: "i",
                                  servedAt: Date(timeIntervalSince1970: 0), arch: true)
        XCTAssertEqual(try object(detail)["arch"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(WireIntakeDetail.self, from: JSONEncoder().encode(detail)).arch, true)
    }

    // MARK: - The fetch op

    /// A read that answers with bytes on its `cid`, so a request like `file.read`, not a command.
    func testVisualFetchIsARequestUnderItsDottedOp() throws {
        let request = FleetRequest.intakeVisualFetch(id: intake, visualID: "pairing-handshake", revision: 3,
                                                     part: WireVisualPart.snapshot, offset: 0, limit: FileLimits.maxChunk)
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: data), request)
        let obj = try object(request)
        XCTAssertEqual(obj["op"] as? String, "intake.visual.fetch")
        XCTAssertEqual(Set(obj.keys), ["op", "intake", "visualID", "revision", "part", "offset", "limit"])
        XCTAssertEqual(obj["intake"] as? String, intake.uuidString)
    }

    func testAnOmittedOffsetIsZero() throws {
        let json = #"{"op":"intake.visual.fetch","intake":"\#(intake.uuidString)","visualID":"x","revision":1,"part":"file:a.txt","limit":10}"#
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: Data(json.utf8)),
                       .intakeVisualFetch(id: intake, visualID: "x", revision: 1, part: "file:a.txt", offset: 0, limit: 10))
    }

    func testPartSpellings() {
        XCTAssertEqual(WireVisualPart.snapshot, "snapshot")
        XCTAssertEqual(WireVisualPart.file("export/index.html"), "file:export/index.html")
        XCTAssertEqual(WireVisualPart.filePath(in: "file:export/index.html"), "export/index.html")
        XCTAssertNil(WireVisualPart.filePath(in: "snapshot"))
        XCTAssertNil(WireVisualPart.filePath(in: "file:"))
        XCTAssertEqual(WireVisualPart.snapshot(state: "paired", size: "wide"), "snapshot@paired-wide")
        XCTAssertEqual(VisualLimits.maxBytes, 10 * 1024 * 1024)
    }

    /// The reply is the existing `fileChunk`, answered on the request's cid: no new `ServerFrame`.
    func testTheReplyIsAFileChunk() throws {
        let frame = ServerFrame.fileChunk(cid: 5, WireFileChunk(path: "pairing-handshake/r3/snapshot.png", size: 3, offset: 0,
                                                                data: Data([1, 2, 3])))
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame)), frame)
        XCTAssertEqual(frame.correlationID, 5)
    }
}
