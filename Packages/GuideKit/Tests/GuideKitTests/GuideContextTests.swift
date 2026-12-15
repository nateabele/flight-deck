import XCTest
@testable import GuideKit

final class GuideContextTests: XCTestCase {
    func testGuidedOnlyWithTheExactFlag() {
        XCTAssertTrue(GuideContext.current(environment: ["FD_GUIDED": "1"], cwd: URL(fileURLWithPath: "/")).guided)
        XCTAssertFalse(GuideContext.current(environment: ["FD_GUIDED": "true"], cwd: URL(fileURLWithPath: "/")).guided)
        XCTAssertFalse(GuideContext.current(environment: [:], cwd: URL(fileURLWithPath: "/")).guided)
    }
    func testLocateWalksUpToTheGuideFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("loc-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let deep = root.appendingPathComponent("src/app")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".guide"), withIntermediateDirectories: true)
        XCTAssertEqual(GuideProject.locate(from: deep)?.root.standardizedFileURL, root.standardizedFileURL)
    }
    /// The regression was an endless walk at "/". The walk runs off the test thread so a return of
    /// the bug fails in two seconds instead of hanging the suite (the stuck thread is abandoned).
    func testLocateReturnsNilWhenNoGuideFolderIsAbove() {
        let done = expectation(description: "locate returns")
        nonisolated(unsafe) var found: GuideProject?
        let start = URL(fileURLWithPath: "/nowhere-\(UUID())/deep")
        DispatchQueue.global().async {
            found = GuideProject.locate(from: start)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertNil(found)
    }
    func testExplainAndWorkerFlagsNeedTheirExactValues() {
        let cwd = URL(fileURLWithPath: "/")
        let on = GuideContext.current(environment: ["FD_GUIDE_EXPLAIN": "more", "FD_GUIDE_ROLE": "worker"], cwd: cwd)
        XCTAssertTrue(on.explainMore)
        XCTAssertTrue(on.isWorker)
        let off = GuideContext.current(environment: ["FD_GUIDE_EXPLAIN": "less", "FD_GUIDE_ROLE": "guide"], cwd: cwd)
        XCTAssertFalse(off.explainMore)
        XCTAssertFalse(off.isWorker)
    }
}
