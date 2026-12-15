import XCTest
@testable import GuideKit

/// The app's word that guided mode was switched off under a tab that is still running.
final class GuideOffMarkerTests: XCTestCase {
    private var temp: URL!
    private var marker: GuideOffMarker!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("off marker \(UUID())")
        for path in ["project/src/app", "other"] {
            try FileManager.default.createDirectory(at: temp.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        marker = GuideOffMarker(folder: temp.appendingPathComponent("state/guide-off"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    private var project: String { temp.appendingPathComponent("project").path }
    private func cwd(_ path: String) -> URL { temp.appendingPathComponent(path) }

    private func guided(_ value: String?, cwd: URL) -> Bool {
        var environment = ["FD_GUIDED": "1"]
        environment[GuideOffMarker.key] = value
        return GuideContext.current(environment: environment, cwd: cwd).guided
    }

    func testATabIsAsLaunchedUntilItsProjectsMarkerIsWrittenAndAgainOnceItIsGone() throws {
        let file = marker.file(for: project).path
        XCTAssertTrue(guided(file, cwd: cwd("project")))
        try marker.write(for: project)
        XCTAssertFalse(guided(file, cwd: cwd("project")))
        XCTAssertTrue(guided(marker.file(for: cwd("other").path).path, cwd: cwd("other")), "another project's tab")
        XCTAssertTrue(guided(nil, cwd: cwd("project")), "a tab launched with no marker to look for")
        marker.clear(for: project)
        XCTAssertTrue(guided(file, cwd: cwd("project")))
    }

    /// Codex trusts one command per hook for all its threads, so a codex hook is given the folder.
    func testGivenTheFolderTheMarkerIsFoundFromAnywhereInsideTheProject() throws {
        let folder = marker.folder.path
        XCTAssertTrue(guided(folder, cwd: cwd("project/src/app")))
        try marker.write(for: project)
        XCTAssertFalse(guided(folder, cwd: cwd("project")))
        XCTAssertFalse(guided(folder, cwd: cwd("project/src/app")))
        XCTAssertTrue(guided(folder, cwd: cwd("other")))
        XCTAssertTrue(guided(folder, cwd: URL(fileURLWithPath: "/")))
    }

    /// codex's hook is given the thread's own folder as the limit for the brief (`FD_GUIDE_ROOT=.`), and
    /// the marker has the same one: a guided project kept inside a switched-off one is its own.
    func testTheOuterProjectsMarkerDoesNotSwitchOffAnInnerOne() throws {
        try marker.write(for: project)
        func guided(_ root: String?) -> Bool {
            var environment = ["FD_GUIDED": "1", GuideOffMarker.key: marker.folder.path]
            environment[GuideProject.rootKey] = root
            return GuideContext.current(environment: environment, cwd: cwd("project/src/app")).guided
        }
        XCTAssertTrue(guided("."))
        XCTAssertFalse(guided(cwd("project").path))
        XCTAssertFalse(guided(nil), "no limit: every folder above is asked")
        try marker.write(for: cwd("project/src/app").path)
        XCTAssertFalse(guided("."))
    }

    /// The marker names the project, and a thread in a worktree of it works in no folder of the
    /// project. Its own copy of the brief would have gone on refusing questions.
    func testAWorktreeIsOffWithTheCheckoutItWasMadeFrom() throws {
        for (path, text) in [("project/.git/worktrees/feat/commondir", "../..\n"),
                             ("trees/feat/.git", "gitdir: \(temp.path)/project/.git/worktrees/feat\n")] {
            let file = cwd(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        func guided() -> Bool {
            GuideContext.current(environment: ["FD_GUIDED": "1", GuideOffMarker.key: marker.folder.path, GuideProject.rootKey: "."],
                                 cwd: cwd("trees/feat")).guided
        }
        XCTAssertTrue(guided())
        try marker.write(for: project)
        XCTAssertFalse(guided())
    }

    /// An agent reports the resolved path of a project the person opened through a link.
    func testALinkAndTheFolderItNamesShareAMarker() throws {
        let link = cwd("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cwd("project"))
        XCTAssertEqual(marker.file(for: link.path), marker.file(for: project))
    }

    func testAnUnreadableMarkerSaysNothing() throws {
        try marker.write(for: project)
        let file = marker.file(for: project)
        try Data("garbage".utf8).write(to: file)
        XCTAssertTrue(guided(file.path, cwd: cwd("project")))
        XCTAssertTrue(guided("", cwd: cwd("project")))
        try marker.write(for: project)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertTrue(guided(file.path, cwd: cwd("project")))
    }

    /// The hook process may be started elsewhere; the payload says where the agent is.
    func testAHookAllowsOnceItsProjectIsOff() throws {
        let repo = GuideProject(root: cwd("project"))
        try FileManager.default.createDirectory(at: repo.guideDirectory, withIntermediateDirectories: true)
        try Data("# Direction\n".utf8).write(to: repo.briefURL)
        _ = try Brief.confirm(in: repo, via: "test", now: Date())
        let stdin = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse", "cwd": cwd("project/src/app").path,
            "tool_name": "AskUserQuestion", "tool_input": [String: Any](),
        ] as [String: Any])
        func answer() -> Data {
            HookRunner.run(.askGate, agent: .claude, stdin: stdin,
                           environment: ["FD_GUIDED": "1", GuideOffMarker.key: marker.folder.path],
                           cwd: URL(fileURLWithPath: "/")).stdout
        }
        XCTAssertFalse(answer().isEmpty, "the gate refuses while the project is guided")
        try marker.write(for: project)
        XCTAssertTrue(answer().isEmpty)
    }
}
