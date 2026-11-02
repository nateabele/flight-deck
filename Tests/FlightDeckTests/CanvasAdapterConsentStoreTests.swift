import XCTest
@testable import FlightDeck

/// A recorded decision has to be readable afterwards by the next question: the store is the only memory of an Allow. On macOS 26 a file written with the
/// iOS data-protection class `completeFileProtectionUnlessOpen` is written without error and then refuses every read (EPERM), so the Allow was recorded and
/// the very next selection asked again. These tests write through the product code and read back, on whichever macOS runs them.
final class CanvasAdapterConsentStoreTests: XCTestCase {
    private let bundleA = String(repeating: "ab", count: 32), bundleB = String(repeating: "cd", count: 32)
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("canvas-consent-store-" + UUID().uuidString) }
    func testARecordedAllowIsReadableByTheSameAndByANewStoreAndOnlyForThatBundleAndCanvas() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let store = CanvasAdapterConsentFile(root: url)
        XCTAssertFalse(store.isAllowed(canvasId: "canvas-a", bundleHash: bundleA))
        try store.allow(canvasId: "canvas-a", bundleHash: bundleA)
        XCTAssertTrue(store.isAllowed(canvasId: "canvas-a", bundleHash: bundleA), "the Allow just recorded is not readable")
        XCTAssertTrue(CanvasAdapterConsentFile(root: url).isAllowed(canvasId: "canvas-a", bundleHash: bundleA), "a new store (a restart) does not see it")
        XCTAssertFalse(store.isAllowed(canvasId: "canvas-a", bundleHash: bundleB), "another bundle is allowed")
        XCTAssertFalse(store.isAllowed(canvasId: "canvas-b", bundleHash: bundleA), "another canvas is allowed")
        let file = url.appendingPathComponent("canvas-a/adapter-consent.json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertNoThrow(try Data(contentsOf: file))
    }
    func testASecondAllowKeepsTheFirstAndAnInvalidHashIsRefused() throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let store = CanvasAdapterConsentFile(root: url)
        try store.allow(canvasId: "canvas-a", bundleHash: bundleA); try store.allow(canvasId: "canvas-a", bundleHash: bundleB)
        XCTAssertTrue(store.isAllowed(canvasId: "canvas-a", bundleHash: bundleA)); XCTAssertTrue(store.isAllowed(canvasId: "canvas-a", bundleHash: bundleB))
        XCTAssertThrowsError(try store.allow(canvasId: "canvas-a", bundleHash: "not-a-hash"))
        XCTAssertFalse(store.isAllowed(canvasId: "canvas-a", bundleHash: "not-a-hash"))
    }
}
