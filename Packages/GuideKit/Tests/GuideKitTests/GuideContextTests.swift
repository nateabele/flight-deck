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

    // MARK: Where the search stops

    private var temp = FileManager.default.temporaryDirectory.appendingPathComponent("ceiling \(UUID())").resolvingSymlinksInPath()
    override func tearDown() { try? FileManager.default.removeItem(at: temp) }

    @discardableResult
    private func folder(_ path: String) throws -> URL {
        let url = temp.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func write(_ text: String, to path: String) throws {
        try folder((path as NSString).deletingLastPathComponent)
        try Data(text.utf8).write(to: temp.appendingPathComponent(path))
    }
    /// What a tab of project `root` finds from `cwd`, as a path under `temp`.
    private func found(from cwd: URL, root: String) -> String? {
        GuideContext.current(environment: ["FD_GUIDE_ROOT": temp.appendingPathComponent(root).path], cwd: cwd)
            .project.map { String($0.root.resolvingSymlinksInPath().path.dropFirst(temp.path.count + 1)) }
    }

    func testTheSearchStopsAtTheTabsProject() throws {
        try folder("home/.guide")
        let deep = try folder("home/app/src/ui")
        XCTAssertNil(found(from: deep, root: "home/app"), "a brief above the project is not this project's")
        try folder("home/app/.guide")
        XCTAssertEqual(found(from: deep, root: "home/app"), "home/app")
        XCTAssertEqual(found(from: temp.appendingPathComponent("home/app"), root: "home/app"), "home/app")
    }
    /// The tab's project can be named through a link, or in another case, while the agent reports
    /// the real path. Compared as text the search would run past it.
    func testTheProjectIsRecognisedThroughALink() throws {
        try folder("home/.guide")
        let deep = try folder("home/app/src")
        try FileManager.default.createSymbolicLink(at: temp.appendingPathComponent("link"), withDestinationURL: temp.appendingPathComponent("home/app"))
        XCTAssertNil(found(from: deep, root: "link"))
        try folder("home/app/.guide")
        XCTAssertEqual(found(from: deep, root: "link"), "home/app")
        let link = temp.appendingPathComponent("link")
        XCTAssertEqual(GuideProject.locate(from: deep, ceiling: link)?.root.path, link.path, "one spelling, with a brief or without")
    }
    /// A worktree made outside the project holds its own copy of the brief once that is committed,
    /// and an amendment there is judged by that copy. One from before the brief uses the project's.
    func testAWorktreeOutsideTheProjectUsesItsOwnBriefThenTheProjects() throws {
        try folder("app/.guide")
        try write("../..\n", to: "app/.git/worktrees/feat/commondir")
        try write("gitdir: \(temp.path)/app/.git/worktrees/feat\n", to: "trees/feat/.git")
        let deep = try folder("trees/feat/src")
        XCTAssertEqual(found(from: deep, root: "app"), "app")
        try folder("trees/.guide")
        XCTAssertEqual(found(from: deep, root: "app"), "app", "nothing above the worktree is read")
        try folder("trees/feat/.guide")
        XCTAssertEqual(found(from: deep, root: "app"), "trees/feat")
        // git can write the link as a relative path too (`worktree.useRelativePaths`).
        try write("gitdir: ../../app/.git/worktrees/feat\n", to: "trees/feat/.git")
        XCTAssertEqual(found(from: temp.appendingPathComponent("trees/feat"), root: "app"), "trees/feat")
    }
    /// The home folder holds every product, so a brief there would be each one's, and a second product
    /// would overwrite the first's. It is no project: not where the search starts, not as the tab's own
    /// folder, and not above a project.
    func testTheHomeFolderIsNeverAProject() throws {
        let home = try folder("home"), app = try folder("home/work/app")
        try folder("home/.guide")
        try folder(".guide")
        XCTAssertNil(GuideProject.locate(from: app, home: home))
        XCTAssertNil(GuideProject.locate(from: home, home: home))
        let tab = ["FD_GUIDE_ROOT": home.path]
        for cwd in [home, app] {
            XCTAssertNil(GuideProject.locate(from: cwd, ceiling: home, home: home))
            XCTAssertNil(GuideProject.current(environment: tab, cwd: cwd, home: home))
        }
        try folder("home/work/.guide")
        XCTAssertEqual(GuideProject.locate(from: app, home: home)?.root.lastPathComponent, "work")
        XCTAssertEqual(GuideProject.current(environment: tab, cwd: app, home: home)?.root.lastPathComponent, "work")
    }
    /// Two products side by side: the second is not judged by the first's brief, nor written over it.
    func testASecondProductHasItsOwnFolder() throws {
        let home = try folder("home"), second = try folder("home/Products/Second")
        try folder("home/Products/First/.guide")
        let project = GuideProject.current(environment: ["FD_GUIDE_ROOT": second.path], cwd: second, home: home)
        XCTAssertEqual(project?.root.lastPathComponent, "Second")
        XCTAssertEqual(project.map { Brief.state(in: $0).label }, "absent")
    }
    /// Before its first brief a project is still known: it is where `guide-start` writes one.
    func testAProjectWithoutABriefIsTheTabsOwnFolder() throws {
        let app = try folder("app"), deep = try folder("app/src")
        XCTAssertEqual(GuideProject.current(environment: ["FD_GUIDE_ROOT": app.path], cwd: deep)?.root.path, app.path)
        XCTAssertNil(GuideProject.current(environment: [:], cwd: deep))
        XCTAssertNil(GuideProject.current(environment: ["FD_GUIDE_ROOT": ""], cwd: deep))
    }
    /// An agent that stepped into some other checkout still works for the tab's project.
    func testAnotherRepositoryOutsideTheProjectIsIgnored() throws {
        try folder("app/.git")
        try folder("other/.git")
        try folder("other/.guide")
        let deep = try folder("other/src")
        XCTAssertNil(found(from: deep, root: "app"))
        try folder("app/.guide")
        XCTAssertEqual(found(from: deep, root: "app"), "app")
    }
    /// A project folder that was renamed under a running tab bounds nothing.
    func testAProjectFolderThatIsGoneIsNoLimit() throws {
        try folder("new/.guide")
        XCTAssertEqual(found(from: try folder("new/src"), root: "old"), "new")
    }
}
