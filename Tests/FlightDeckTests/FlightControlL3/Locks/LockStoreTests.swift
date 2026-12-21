import IntakeKit
import XCTest
@testable import FlightDeck

@MainActor
final class LockStoreTests: XCTestCase {
    private var root: URL!
    private var directory: URL { root.appendingPathComponent("locks") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lock-store-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func table(_ path: String = "a.swift") -> LockTable {
        // A fractional time: the 120 s rule reads it, so a save must not round it.
        let at = Date(timeIntervalSince1970: 1_790_000_000.123456)
        return LockTable([LockEntry(resource: path, mode: .shared,
                                    holder: LockHolder(session: UUID(), agentName: "CopperDuck", task: "t1", lane: "main"),
                                    since: at, touchedAt: at + 0.25, sawDirty: true, byHand: true)])
    }

    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() }

    func testSaveThenLoadRoundTrips() throws {
        let one = table(), two = table("b \n\"c\".swift")
        let store = LockStore(root: root)
        XCTAssertTrue(store.isWriter)
        store.save(one, project: "/p")
        store.save(two, project: "/q")
        XCTAssertEqual(store.load(), ["/p": one, "/q": two])
        // The first 16 hex digits of SHA-256("/p").
        let file = directory.appendingPathComponent("00d74baf14ea415c.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(json["v"] as? Int, 1)
        XCTAssertEqual(json["project"] as? String, "/p")
        XCTAssertEqual((json["locks"] as? [Any])?.count, 1)
    }

    private func landing() -> LandingHold {
        LandingHold(run: UUID(), branch: "fc/search-1a2b3c4d", paths: ["a.swift", "b.swift"], since: Date(timeIntervalSince1970: 1_790_000_000.5))
    }

    /// Where project "/p" is saved.
    private var file: URL { directory.appendingPathComponent("00d74baf14ea415c.json") }
    private func json() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    func testLandingHoldsAreSavedWithTheLocks() throws {
        var held = table()
        held.hold(landing())
        let store = LockStore(root: root)
        store.save(held, project: "/p")
        XCTAssertEqual(store.load(), ["/p": held])
        XCTAssertEqual(try json()["v"] as? Int, 1)
        XCTAssertEqual((try json()["landings"] as? [Any])?.count, 1)
        store.save(table(), project: "/p")
        XCTAssertNil(try json()["landings"])
    }

    func testALockFileFromPhaseTwoStillLoads() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let session = "6F1C5B1E-3B0C-4C53-9F0B-0B7E4C1D2A3F"
        let old = #"{"locks":[{"byHand":false,"holder":{"agentName":"CopperDuck","lane":"main","session":"\#(session)","task":"t1"},"#
            + #""mode":"exclusive","resource":"a.swift","sawDirty":true,"since":700000000.25,"touchedAt":700000001.5}],"project":"/p","v":1}"#
        try Data(old.utf8).write(to: file)
        let entry = LockEntry(resource: "a.swift", mode: .exclusive,
                              holder: LockHolder(session: try XCTUnwrap(UUID(uuidString: session)), agentName: "CopperDuck", task: "t1", lane: "main"),
                              since: Date(timeIntervalSinceReferenceDate: 700_000_000.25),
                              touchedAt: Date(timeIntervalSinceReferenceDate: 700_000_001.5), sawDirty: true, byHand: false)
        XCTAssertEqual(LockStore(root: root).load(), ["/p": LockTable([entry])])
    }

    /// The shape the app before landings reads. It moves a file that does not fit aside, locks and all.
    private struct PhaseTwoFile: Decodable { var v: Int; var project: String; var locks: [LockEntry] }

    func testAnAppBeforeLandingsLoadsEveryLock() throws {
        var held = table()
        held.hold(landing())
        LockStore(root: root).save(held, project: "/p")
        let old = try JSONDecoder().decode(PhaseTwoFile.self, from: Data(contentsOf: file))
        XCTAssertEqual(old.v, 1)
        XCTAssertEqual(old.locks, held.entries)
    }

    func testLandingsThatDoNotDecodeLoseNoLock() throws {
        let good = table()
        let store = LockStore(root: root)
        store.save(good, project: "/p")
        var changed = try json()
        changed["landings"] = ["a shape this build does not know"]
        try JSONSerialization.data(withJSONObject: changed).write(to: file)
        XCTAssertEqual(store.load(), ["/p": good])
    }

    func testNothingSavedLoadsEmpty() { XCTAssertEqual(LockStore(root: root).load(), [:]) }

    func testANewerFileIsMovedAside() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let newer = Data(#"{"v":2,"project":"/p","locks":"a shape this build does not know"}"#.utf8)
        try newer.write(to: directory.appendingPathComponent("0123456789abcdef.json"))
        XCTAssertEqual(LockStore(root: root).load(), [:])
        let aside = try XCTUnwrap(names().first { $0.hasPrefix("0123456789abcdef.json.v2-") })
        XCTAssertFalse(try names().contains("0123456789abcdef.json"))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(aside)), newer)
    }

    func testACorruptFileIsMovedAsideAndTheOthersLoad() throws {
        let good = table()
        let store = LockStore(root: root)
        store.save(good, project: "/p")
        try Data("not json".utf8).write(to: directory.appendingPathComponent("0123456789abcdef.json"))
        XCTAssertEqual(store.load(), ["/p": good])
        XCTAssertTrue(try names().contains { $0.hasPrefix("0123456789abcdef.json.corrupt-") })
        XCTAssertFalse(try names().contains("0123456789abcdef.json"))
    }

    func testOnlyOneStoreIsTheWriterAndTheNextTakesOver() {
        var first: LockStore? = LockStore(root: root)
        let second = LockStore(root: root)
        XCTAssertEqual(first?.isWriter, true)
        XCTAssertFalse(second.isWriter)
        second.save(table(), project: "/p")
        XCTAssertEqual(second.load(), [:], "a store that is not the writer writes nothing")
        first = nil
        XCTAssertTrue(second.isWriter, "an app swap: the old instance is gone")
    }
}
