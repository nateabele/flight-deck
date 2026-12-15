import GuideKit
import XCTest
@testable import FlightDeck

/// The built `fd-guide`, given what the app really hands it. Its `main.swift` has no other test, and
/// each half of these joins passes alone: the app's variables, and the package that reads them.
final class GuideToolTests: XCTestCase {
    private var temp: URL!
    private var markers: GuideOffMarker!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("guide tool \(UUID().uuidString)")
        markers = GuideOffMarker(folder: temp.appendingPathComponent("it's a state/guide-off"))
        for name in ["one", "two", "one/nested"] {
            let project = GuideProject(root: temp.appendingPathComponent(name))
            try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
            try Data("# Direction\n".utf8).write(to: project.briefURL)
            try Brief.confirm(in: project, via: "test", now: Date())
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    /// The test bundle is built into the app's `Contents/PlugIns/`, so this is the tool of this build.
    private func tool() throws -> URL {
        let app = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let url = app.appendingPathComponent("MacOS/fd-guide")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw XCTSkip("the test bundle is not inside a built app: \(url.path)")
        }
        return url
    }

    private func environment(_ name: String, explainMore: Bool = false) throws -> [String: String] {
        let project = temp.appendingPathComponent(name).path
        return GuideLaunch.environment(guided: true, explainMore: explainMore, worker: false, guideBinary: try tool(),
                                       root: project, offMarker: markers.file(for: project))
    }

    private func run(_ executable: URL, _ arguments: [String], environment: [String: String], stdin: Data = Data()) throws -> Data {
        let process = Process(), input = Pipe(), output = Pipe()
        (process.executableURL, process.arguments) = (executable, arguments)
        process.environment = environment.merging(["PATH": "/usr/bin:/bin", "HOME": temp.path]) { $1 }
        (process.standardInput, process.standardOutput) = (input, output)
        try process.run()
        input.fileHandleForWriting.write(stdin)
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }

    private func status(_ environment: [String: String]) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: run(tool(), ["brief", "status"], environment: environment)) as? [String: Any])
    }

    /// Every guide skill goes on only when this says `guided: true`. Read from `FD_GUIDED` alone, a
    /// skill started in a tab whose project had been switched off.
    func testBriefStatusSaysNotGuidedOnceTheProjectIsSwitchedOff() throws {
        let tab = try environment("one"), project = temp.appendingPathComponent("one").path
        XCTAssertEqual(try status(tab)["guided"] as? Bool, true)
        try markers.write(for: project)
        XCTAssertEqual(try status(tab)["guided"] as? Bool, false)
        XCTAssertEqual(try status(environment("two"))["guided"] as? Bool, true, "another project's tab")
        markers.clear(for: project)
        XCTAssertEqual(try status(tab)["guided"] as? Bool, true)
        XCTAssertEqual(try status(tab.merging(GuideLaunch.standDown) { $1 })["guided"] as? Bool, false,
                       "a plain codex thread on a daemon that a guided tab started")
    }
}
