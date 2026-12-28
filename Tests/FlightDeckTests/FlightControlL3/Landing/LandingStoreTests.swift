import IntakeKit
import XCTest
@testable import FlightDeck

@MainActor
final class LandingStoreTests: XCTestCase {
    private var root: URL!
    private let at = Date(timeIntervalSince1970: 1_790_000_000.25)

    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("landings-\(UUID().uuidString)") }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var folder: URL { root.appendingPathComponent("landings") }
    private var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    private func book() -> LandingBook {
        let run = LandingRun(project: "/p/A", intake: UUID(), swarm: UUID(), title: "History", branch: "fc/h", worktree: "/p/A.fc/h", waves: [2],
                             stage: .testing, since: at, startedAt: at, source: "s", mainTip: "m", merge: "M", gates: [UUID()])
        var book = LandingBook()
        book.runs = [run]
        book[notes: run.id].wait = LandingWait(.stack("web", ["CopperDuck"]), since: at)
        book[notes: run.id].told = [UUID()]
        book[notes: run.id].goesOnWith = .settings
        book.landed = [run.intake.uuidString: [1]]
        book.turn = run.id
        book.tests = Set(run.gates)
        book.logs = [run.intake.uuidString: run.gates[0]]
        book.mainTests = [.init(commit: "m", command: "make test", run: UUID())]
        book.redMain = .init(commit: "m", failures: ["t"], run: nil, task: "A-1", intake: run.intake)
        book.folder = .init(made: "x", setup: UUID())
        book.behind = ["fc/h"]
        return book
    }

    /// The only instance that makes the folder is one with a landing to save.
    func testNothingIsMadeByReading() {
        let store = LandingStore(root: root)
        XCTAssertFalse(store.isThere)
        XCTAssertEqual(store.load(), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testEverythingComesBack() {
        let book = book(), other = LandingBook()
        LandingStore(root: root).save(book, project: "/p/A")
        LandingStore(root: root).save(other, project: "/p/B")
        XCTAssertEqual(LandingStore(root: root).load(), ["/p/A": book, "/p/B": other])
        XCTAssertFalse(book.isEmpty)
        XCTAssertTrue(other.isEmpty)
        XCTAssertEqual(files.count, 2)
    }

    /// A field that this build cannot read costs that field. The runs stay.
    func testAStrangeFieldLosesNoRun() throws {
        let book = book()
        LandingStore(root: root).save(book, project: "/p/A")
        let url = folder.appendingPathComponent(files[0])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var inner = try XCTUnwrap(object["book"] as? [String: Any])
        inner["folder"] = 7
        inner["notes"] = nil
        inner["behind"] = ["x": 1]
        object["book"] = inner
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let read = try XCTUnwrap(LandingStore(root: root).load()["/p/A"])
        XCTAssertEqual(read.runs, book.runs)
        XCTAssertNil(read.folder)
        XCTAssertEqual(read.landed, book.landed)
        XCTAssertEqual(files.count, 1)
    }

    func testWhatCannotBeReadIsKept() throws {
        LandingStore(root: root).save(book(), project: "/p/A")
        let url = folder.appendingPathComponent(files[0])
        // One run of two.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var inner = try XCTUnwrap(object["book"] as? [String: Any])
        inner["runs"] = (inner["runs"] as? [Any] ?? []) + [["id": "nonsense"]]
        object["book"] = inner
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        XCTAssertEqual(LandingStore(root: root).load()["/p/A"]?.runs.count, 1)
        XCTAssertEqual(files.filter { $0.contains(".partly-") }.count, 1)
        for (text, tag) in [("{", ".corrupt-"), (#"{"v":2,"project":"/p/A","book":{}}"#, ".v2-")] {
            try Data(text.utf8).write(to: url)
            XCTAssertEqual(LandingStore(root: root).load(), [:], tag)
            XCTAssertEqual(files.filter { $0.contains(tag) }.count, 1, "\(files)")
        }
        // The Integrator's file is none of these.
        try Data("{".utf8).write(to: folder.appendingPathComponent("agents.json"))
        XCTAssertEqual(LandingStore(root: root).load(), [:])
        XCTAssertTrue(files.contains("agents.json"))
    }
}
