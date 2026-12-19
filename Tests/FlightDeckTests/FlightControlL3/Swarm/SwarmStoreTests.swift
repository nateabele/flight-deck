import XCTest
import IntakeKit
@testable import FlightDeck

/// swarms.json is what a relaunch reads, and the one rule it carries is spec §2's: a swarm that
/// was running comes back paused, with a banner, and claims nothing until a human resumes it.
@MainActor
final class SwarmStoreTests: XCTestCase {
    private var root: URL!
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-store-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func record(_ state: SwarmState, project: String = "/p") -> SwarmRecord {
        SwarmRecord(id: UUID(), project: project, cap: 3, poolCaps: [:], filter: .allReady,
                    state: state, agents: [], createdAt: at)
    }

    func testSaveThenLoadRoundTrips() {
        let store = SwarmStore(root: root)
        let records = [record(.running), record(.stopped, project: "/q")]
        store.save(records)
        XCTAssertEqual(SwarmStore(root: root).load(), records)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("swarms.json").path))
    }

    /// A swarms.json from before auto existed still loads, as a swarm whose cap was chosen by hand;
    /// one that is auto keeps being auto across a relaunch.
    func testAutoSurvivesARelaunchAndAnOldFileLoadsManual() throws {
        var auto = record(.running)
        auto.autoCap = true
        let store = SwarmStore(root: root)
        store.save([auto])
        XCTAssertEqual(SwarmStore(root: root).restore().map(\.autoCap), [true])

        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        file["swarms"] = try XCTUnwrap(file["swarms"] as? [[String: Any]]).map { var old = $0; old["autoCap"] = nil; return old }
        try JSONSerialization.data(withJSONObject: file).write(to: store.fileURL)
        let old = SwarmStore(root: root).load()
        XCTAssertEqual(old.map(\.autoCap), [false])
        XCTAssertEqual(old.map(\.cap), [3])
    }

    /// Quitting never pauses or stops a swarm.
    func testEverySwarmComesBackInTheStateItWasIn() {
        let store = SwarmStore(root: root)
        let states: [SwarmState] = [.running, .draining, .paused, .idle, .stopped]
        var saved = states.enumerated().map { record($1, project: "/\($0)") }
        saved[2].banner = "Paused: 3 launches in a row failed for k"
        store.save(saved)
        let restored = SwarmStore(root: root).restore()
        XCTAssertEqual(restored.map(\.state), states)
        XCTAssertEqual(restored.map(\.banner), saved.map(\.banner))
    }

    /// A swarm that paused itself on purpose (its lane, a landing) stays paused: only the banner that the build
    /// before this one gave every swarm at launch means "running".
    func testASwarmPausedOnPurposeStaysPausedAfterARestart() {
        let store = SwarmStore(root: root)
        let banners = ["Its worktree could not be made: its setup command failed with exit code 3",
                       "Its worktree is on no branch, not on fc/search-1a2b3c4d",
                       "Paused: 3 launches in a row failed for k"]
        let saved = banners.enumerated().map { i, banner -> SwarmRecord in
            var r = record(.paused, project: "/\(i)"); r.banner = banner; return r
        }
        store.save(saved)
        let restored = SwarmStore(root: root).restore()
        XCTAssertEqual(restored.map(\.state), [.paused, .paused, .paused])
        XCTAssertEqual(restored.map(\.banner), banners)
    }

    /// Saved by a build that paused running swarms at launch, and quit before it resumed them.
    func testASwarmAnOlderBuildsRestartPausedRunsAgain() {
        let store = SwarmStore(root: root)
        var old = record(.paused, project: "/a"); old.banner = SwarmStore.restartBanner
        store.save([old])
        let restored = SwarmStore(root: root).restore()
        XCTAssertEqual(restored.map(\.state), [.running])
        XCTAssertEqual(restored.map(\.banner), [nil])
    }

    func testMissingOrCorruptFileLoadsEmpty() throws {
        XCTAssertEqual(SwarmStore(root: root).load(), [])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: root.appendingPathComponent("swarms.json"))
        XCTAssertEqual(SwarmStore(root: root).load(), [], "a corrupt file must not crash the app at launch")
    }

    func testLogAppendsOneLinePerEntryPerSwarm() throws {
        let store = SwarmStore(root: root)
        let a = UUID(), b = UUID()
        store.append(SwarmLogEntry(at: at, kind: .launch, detail: "cap 3"), swarm: a)
        store.append(SwarmLogEntry(at: at, kind: .claim, task: "fx-a", detail: "BlueLake"), swarm: a)
        store.append(SwarmLogEntry(at: at, kind: .pause), swarm: b)
        XCTAssertEqual(store.log(swarm: a).map(\.kind), [.launch, .claim])
        XCTAssertEqual(store.log(swarm: b).map(\.kind), [.pause])
        let text = try String(contentsOf: root.appendingPathComponent("swarm-log/\(a.uuidString).jsonl"), encoding: .utf8)
        XCTAssertEqual(text.split(separator: "\n").count, 2)
    }

    func testDefaultRootFollowsTheStateDirectoryHelper() {
        XCTAssertEqual(SwarmStore.defaultRoot(stateDirectory: nil), FileSessionPersistence.defaultDirectory())
        let custom = URL(fileURLWithPath: "/tmp/custom-state", isDirectory: true)
        XCTAssertEqual(SwarmStore.defaultRoot(stateDirectory: custom), custom)
    }

    /// A file that does not decode loads empty (the app must launch), and the next save would
    /// overwrite the only copy of every swarm in it. It is moved aside first.
    func testACorruptFileIsMovedAsideNotOverwritten() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: root.appendingPathComponent("swarms.json"))
        let store = SwarmStore(root: root)
        XCTAssertEqual(store.load(), [])
        store.save([record(.running)])
        let aside = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .first { $0.hasPrefix("swarms.json.corrupt-") })
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(aside), encoding: .utf8), "not json")
        XCTAssertEqual(store.load().count, 1)
    }

    func testTheStoreWritesVersion2AndReadsVersion1() throws {
        let store = SwarmStore(root: root)
        let records = [record(.running)]
        store.save(records)
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        XCTAssertEqual(file["v"] as? Int, 2)

        var object = try XCTUnwrap(file["swarms"] as? [[String: Any]])
        object = object.map { var old = $0; for k in ["lane", "waitingOn", "stopCause"] { old[k] = nil }; return old }
        let v1 = try JSONSerialization.data(withJSONObject: ["v": 1, "swarms": object])
        try v1.write(to: store.fileURL)
        XCTAssertEqual(SwarmStore(root: root).load(), records)
    }

    /// A newer build's file is not this build's to rewrite in the old format.
    func testANewerVersionsFileIsMovedAsideNotOverwritten() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let newer = #"{"v":3,"swarms":[]}"#
        try Data(newer.utf8).write(to: root.appendingPathComponent("swarms.json"))
        let store = SwarmStore(root: root)
        XCTAssertEqual(store.load(), [])
        store.save([record(.running)])
        let aside = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .first { $0.hasPrefix("swarms.json.v3-") })
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(aside), encoding: .utf8), newer)
    }
}
