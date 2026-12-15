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
