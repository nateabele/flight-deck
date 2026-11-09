import XCTest
@testable import FlightDeck

final class PeerTargetResolutionTests: XCTestCase {
    private let a = "e0fee067-1111-4222-8333-444455556666"
    private let b = "b340cf12-1111-4222-8333-444455556666"
    private let c = "b340cf99-1111-4222-8333-444455556666"
    private let sessionA = "aaaa1111-1111-4222-8333-444455556666"

    private func peers() -> [[String: Any]] {
        [["name": "Plan Tab", "tabId": a, "sessionId": sessionA, "address": "uds:/tmp/1.sock"],
         ["name": "Review", "tabId": b, "sessionId": b, "address": "uds:/tmp/2.sock"],
         ["name": "review", "tabId": c, "sessionId": c, "address": "uds:/tmp/3.sock"],
         ["name": "Solo", "sessionId": "5555aaaa-1111-4222-8333-444455556666", "address": "uds:/tmp/4.sock"]]
    }
    private func resolve(_ target: String) throws -> String? {
        try PeerMessagingService.resolve(target: target, in: peers())?["address"] as? String
    }
    private func failure(_ target: String) -> String {
        do { _ = try resolve(target); return "" } catch { return "\(error)" }
    }

    func testExactIdsAndAddressUnchanged() throws {
        XCTAssertEqual(try resolve(a.uppercased()), "uds:/tmp/1.sock")
        XCTAssertEqual(try resolve(sessionA), "uds:/tmp/1.sock")
        XCTAssertEqual(try resolve("uds:/tmp/2.sock"), "uds:/tmp/2.sock")
    }
    func testUnknownUDSAddressResolvesToNilForDirectUse() throws {
        XCTAssertNil(try resolve("uds:/tmp/other.sock"))
    }
    func testExactTitleBeatsCaseInsensitive() throws {
        XCTAssertEqual(try resolve("Review"), "uds:/tmp/2.sock")
        XCTAssertEqual(try resolve("review"), "uds:/tmp/3.sock")
    }
    func testCaseInsensitiveTitleFallback() throws {
        XCTAssertEqual(try resolve("plan tab"), "uds:/tmp/1.sock")
        XCTAssertEqual(try resolve("SOLO"), "uds:/tmp/4.sock")
    }
    func testUniquePrefixOfTabOrSessionID() throws {
        XCTAssertEqual(try resolve("E0FEE067"), "uds:/tmp/1.sock")
        XCTAssertEqual(try resolve("e0fe"), "uds:/tmp/1.sock")
        XCTAssertEqual(try resolve("e0fee067-1111"), "uds:/tmp/1.sock")
        XCTAssertEqual(try resolve("aaaa1111"), "uds:/tmp/1.sock")
        XCTAssertEqual(try resolve("5555AAAA"), "uds:/tmp/4.sock")
    }
    func testTitleBeatsPrefix() throws {
        let list: [[String: Any]] = [["name": "cafe", "tabId": "11111111-0000-0000-0000-000000000000", "address": "uds:/tmp/x.sock"],
                                     ["name": "other", "tabId": "cafe0000-0000-0000-0000-000000000000", "address": "uds:/tmp/y.sock"]]
        XCTAssertEqual(try PeerMessagingService.resolve(target: "cafe", in: list)?["address"] as? String, "uds:/tmp/x.sock")
    }
    func testShortPrefixIsNotAPrefixSearch() {
        XCTAssertTrue(failure("e0f").hasPrefix("no reachable peer e0f"))
    }
    func testAmbiguousPrefixListsCandidates() {
        let text = failure("b340")
        XCTAssertTrue(text.contains("ambiguous"), text)
        XCTAssertTrue(text.contains("Review (b340cf12)"), text)
        XCTAssertTrue(text.contains("review (b340cf99)"), text)
    }
    func testNoMatchListsReachableNamesCappedAtTen() {
        let text = failure("nothing-here")
        XCTAssertTrue(text.hasPrefix("no reachable peer nothing-here"), text)
        XCTAssertTrue(text.contains("Plan Tab") && text.contains("Solo"), text)
        let many = (0..<15).map { ["name": "tab\($0)", "tabId": String(format: "%08x-0000-0000-0000-000000000000", $0 + 1), "address": "uds:/tmp/\($0).sock"] as [String: Any] }
        do { _ = try PeerMessagingService.resolve(target: "zzzz", in: many); XCTFail() }
        catch {
            let text = "\(error)"
            XCTAssertTrue(text.contains("tab9") && !text.contains("tab10"), text)
        }
    }
}
