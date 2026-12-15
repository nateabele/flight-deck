import XCTest
@testable import GuideKit

/// How `fd-guide` finds the `flightdeck` it relays to. A shared codex or OpenCode server has no
/// `FLIGHTDECK_CLI`, so the variable alone left those agents unable to ask for the confirm card.
final class FlightDeckCLITests: XCTestCase {
    private var temp: URL!
    private var macOS: URL { temp.appendingPathComponent("Fake App.app/Contents/MacOS") }

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("cli-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    @discardableResult
    private func tool(_ url: URL, mode: Int = 0o755) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    func testTheTabsOwnCLIComesFirst() throws {
        let named = try tool(temp.appendingPathComponent("named/flightdeck"))
        let guide = try tool(macOS.appendingPathComponent("fd-guide"))
        try tool(macOS.appendingPathComponent("flightdeck"))
        XCTAssertEqual(FlightDeckCLI.locate(environment: ["FLIGHTDECK_CLI": named.path], guideExecutable: guide)?.path, named.path)
    }

    func testWithoutTheVariableItIsTheOneBesideFDGuide() throws {
        let guide = try tool(macOS.appendingPathComponent("fd-guide"))
        let beside = try tool(macOS.appendingPathComponent("flightdeck"))
        let onPath = try tool(temp.appendingPathComponent("bin/flightdeck"))
        for environment in [[:], ["FLIGHTDECK_CLI": ""], ["FLIGHTDECK_CLI": "/gone/flightdeck"]] {
            XCTAssertEqual(FlightDeckCLI.locate(environment: environment.merging(["PATH": onPath.deletingLastPathComponent().path]) { $1 },
                                                guideExecutable: guide)?.path, beside.path, "\(environment)")
        }
    }

    /// A tab runs `fd-guide` through a symlink in its shim directory, which holds no `flightdeck`.
    func testASymlinkToFDGuideIsFollowed() throws {
        let guide = try tool(macOS.appendingPathComponent("fd-guide"))
        let beside = try tool(macOS.appendingPathComponent("flightdeck"))
        let link = temp.appendingPathComponent("shims/fd-guide")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: guide)
        XCTAssertEqual(FlightDeckCLI.locate(environment: [:], guideExecutable: link)?.path, beside.path)
    }

    func testThenPATHAndThenNothing() throws {
        let guide = try tool(macOS.appendingPathComponent("fd-guide"))
        let unusable = try tool(temp.appendingPathComponent("a/flightdeck"), mode: 0o644)
        let usable = try tool(temp.appendingPathComponent("b/flightdeck"))
        let path = [unusable, usable].map { $0.deletingLastPathComponent().path }.joined(separator: ":")
        XCTAssertEqual(FlightDeckCLI.locate(environment: ["PATH": path], guideExecutable: guide)?.path, usable.path)
        XCTAssertNil(FlightDeckCLI.locate(environment: ["PATH": unusable.deletingLastPathComponent().path], guideExecutable: guide))
        XCTAssertNil(FlightDeckCLI.locate(environment: [:], guideExecutable: nil))
    }

    /// `guide-start` acts on each status, so 1 must only ever be the person's "Keep editing". A killed
    /// child reports its signal's number: SIGHUP's 1 would read as that, and SIGQUIT's 3 as "no brief".
    func testOnlyTheAnswersTheSkillKnowsAreRelayed() {
        for status in Int32(0)...3 { XCTAssertEqual(FlightDeckCLI.exitCode(reason: .exit, status: status), status) }
        for status: Int32 in [69, 77, 126, 127, 255] { XCTAssertEqual(FlightDeckCLI.exitCode(reason: .exit, status: status), 69, "\(status)") }
        for signal: Int32 in [1, 2, 3, 9, 15] { XCTAssertEqual(FlightDeckCLI.exitCode(reason: .uncaughtSignal, status: signal), 69, "\(signal)") }
    }
}
