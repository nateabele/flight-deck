import XCTest
@testable import FlightDeck

/// Native authority over project files: confinement, no symlink escape, size and count caps,
/// read-only, originating project only. It never interprets what it reads; TS does.
@MainActor
final class CanvasProjectAccessTests: XCTestCase {
    private var root: URL!
    private var outside: URL!
    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-project-" + UUID().uuidString)
        root = base.appendingPathComponent("project"); outside = base.appendingPathComponent("outside")
        for dir in ["src/components", "assets", ".git", "node_modules/pkg"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try Data(":root{--accent:#07f}".utf8).write(to: root.appendingPathComponent("src/theme.css"))
        try Data("export const Button = 1".utf8).write(to: root.appendingPathComponent("src/components/Button.tsx"))
        try Data("token=1".utf8).write(to: root.appendingPathComponent(".env"))
        try Data("[core]".utf8).write(to: root.appendingPathComponent(".git/config"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    private func access(_ limits: CanvasProjectAccess.Limits = .init(), authorize: @escaping () throws -> Void = {}) -> CanvasProjectAccess {
        CanvasProjectAccess(root: { self.root }, limits: limits, authorize: authorize)
    }
    private func code(_ work: @autoclosure () throws -> Any, file: StaticString = #filePath, line: UInt = #line) -> String? {
        do { _ = try work(); XCTFail("expected a refusal", file: file, line: line); return nil }
        catch let error as CanvasControlError { return error.code }
        catch { XCTFail("unexpected error \(error)", file: file, line: line); return nil }
    }
    func testReadsAndListsRegularFilesInsideTheProjectOnly() throws {
        let project = access()
        XCTAssertEqual(try project.read("src/theme.css"), Data(":root{--accent:#07f}".utf8))
        let names = try project.list("src").map(\.name).sorted()
        XCTAssertEqual(names, ["components", "theme.css"])
        let entry = try XCTUnwrap(project.list("src").first { $0.name == "theme.css" })
        XCTAssertEqual(entry.kind, "file"); XCTAssertEqual(entry.size, 20)
        XCTAssertEqual(try XCTUnwrap(project.list("src").first { $0.name == "components" }).kind, "directory")
        XCTAssertEqual(Set(try project.list("").map(\.name)), ["src", "assets", "node_modules"], "the root lists; secrets stay hidden")
    }
    func testTraversalAbsoluteAndMalformedPathsAreRefused() {
        let project = access()
        for path in ["../outside/secret.txt", "src/../../outside/secret.txt", "/etc/passwd", "src//theme.css", "src/./theme.css", "src/", "a\u{0}b", "src/..", "\\..\\x",
                     String(repeating: "a/", count: 40) + "b", String(repeating: "x", count: 1100)] {
            XCTAssertEqual(code(try project.read(path)), "project_path", path)
        }
        XCTAssertEqual(code(try project.list("../outside")), "project_path")
        XCTAssertEqual(code(try project.read("")), "project_path")
    }
    func testSymlinkedFilesAndDirectoriesCannotEscapeOrBeFollowed() throws {
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("src/leak.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("src/inside.css"), withDestinationURL: root.appendingPathComponent("src/theme.css"))
        let project = access()
        XCTAssertEqual(code(try project.read("src/leak.txt")), "project_symlink")
        XCTAssertEqual(code(try project.read("linked/secret.txt")), "project_symlink")
        XCTAssertEqual(code(try project.list("linked")), "project_symlink")
        XCTAssertEqual(code(try project.read("src/inside.css")), "project_symlink", "no symlink is ever followed, even inside the project")
        XCTAssertEqual(try XCTUnwrap(project.list("src").first { $0.name == "leak.txt" }).kind, "symlink", "listed, never resolved")
        XCTAssertEqual(try XCTUnwrap(project.list("").first { $0.name == "linked" }).size, 0)
    }
    func testASymlinkedProjectRootResolvesOnceAndStaysConfined() throws {
        let link = root.deletingLastPathComponent().appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let project = CanvasProjectAccess(root: { link }, authorize: {})
        XCTAssertEqual(try project.read("src/theme.css"), Data(":root{--accent:#07f}".utf8))
        XCTAssertEqual(code(try project.read("../outside/secret.txt")), "project_path")
    }
    func testOversizeFilesAndBudgetsAreBounded() throws {
        try Data(repeating: 0x61, count: 64).write(to: root.appendingPathComponent("src/exact.txt"))
        try Data(repeating: 0x61, count: 65).write(to: root.appendingPathComponent("src/over.txt"))
        let project = access(.init(maxFileBytes: 64, maxListEntries: 3, maxReads: 3, maxTotalBytes: 130))
        XCTAssertEqual(try project.read("src/exact.txt").count, 64)
        XCTAssertEqual(code(try project.read("src/over.txt")), "project_too_large")
        XCTAssertEqual(try project.read("src/exact.txt").count, 64)
        XCTAssertEqual(code(try project.read("src/exact.txt")), "project_limit", "total byte budget (130) spent after two 64-byte reads")
        let counted = access(.init(maxFileBytes: 64, maxListEntries: 3, maxReads: 2, maxTotalBytes: 1 << 20))
        _ = try counted.read("src/theme.css"); _ = try counted.read("src/theme.css")
        XCTAssertEqual(code(try counted.read("src/theme.css")), "project_limit", "read count budget")
        for i in 0..<4 { try Data().write(to: root.appendingPathComponent("assets/f\(i).png")) }
        XCTAssertEqual(code(try project.list("assets")), "project_limit", "directory listing cap")
    }
    func testSecretsAreDeniedByNameAndHiddenFromListings() throws {
        try Data("k".utf8).write(to: root.appendingPathComponent("src/server.pem"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let project = access()
        for path in [".env", ".git/config", "src/server.pem", ".ssh/id_rsa"] { XCTAssertEqual(code(try project.read(path)), "project_denied", path) }
        XCTAssertEqual(code(try project.list(".git")), "project_denied")
        XCTAssertFalse(try project.list("src").map(\.name).contains("server.pem"))
    }
    func testOnlyRegularFilesAreReadableAndFifosDoNotBlock() throws {
        let fifo = root.appendingPathComponent("src/pipe").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        let project = access()
        XCTAssertEqual(code(try project.read("src/pipe")), "project_not_regular")
        XCTAssertEqual(code(try project.read("src/components")), "project_not_regular")
        XCTAssertEqual(code(try project.read("src/missing.css")), "project_not_found")
        XCTAssertEqual(code(try project.list("src/theme.css")), "project_not_regular")
    }
    func testAccessIsReadOnlyAndLeavesNoTraceInTheProject() throws {
        let file = root.appendingPathComponent("src/theme.css")
        let before = try FileManager.default.attributesOfItem(atPath: file.path)
        let listing = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        let project = access()
        _ = try project.read("src/theme.css"); _ = try project.list("src")
        let after = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        XCTAssertEqual(listing, try FileManager.default.contentsOfDirectory(atPath: root.path).sorted())
    }
    func testAuthorizationRunsBeforeEveryCallAndAnUnavailableRootIsRefused() throws {
        var allowed = true
        let project = access(authorize: { if !allowed { throw CanvasControlError(code: "canvas_disabled", message: "off") } })
        XCTAssertNoThrow(try project.read("src/theme.css"))
        allowed = false
        XCTAssertEqual(code(try project.read("src/theme.css")), "canvas_disabled")
        XCTAssertEqual(code(try project.list("src")), "canvas_disabled")
        let missing = CanvasProjectAccess(root: { nil }, authorize: {})
        XCTAssertEqual(code(try missing.read("src/theme.css")), "project_unavailable")
    }

    final class Runtime: CanvasEngineRuntime {
        let replay: () throws -> Void
        init(_ replay: @escaping () throws -> Void) { self.replay = replay }
        func boot() async throws { try replay() }
        func submit(_ command: String) async throws -> String { "{}" }
        func show() {}; func closeView() {}; func stop() {}
    }
    func testControlBindsAccessToTheOriginatingProjectAndTabAndToEnablement() async throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let me = UUID(), mine = UUID(), foreign = UUID()
        var currentProject: UUID? = mine, enabled = true
        var roots: [UUID: URL] = [mine: root, foreign: outside]
        let control = CanvasControl(root: state, resources: state, enabled: { enabled }, ownerProject: { $0 == me ? currentProject : nil })
        control.runtimeFactory = { _, _, _, replay, _ in Runtime(replay) }
        XCTAssertNil(control.projectAccess(canvasId: "none"))
        let created = try await control.request(.init(operation: "create"), caller: .session(me), scope: .ownSession)
        let id = try XCTUnwrap(CanvasJSON.parse(Data(created.utf8))["canvasId"]?.text)
        XCTAssertNil(control.projectAccess(canvasId: id), "no project root provider, no access")
        control.projectRoot = { roots[$0] }
        let project = try XCTUnwrap(control.projectAccess(canvasId: id))
        XCTAssertEqual(try project.read("src/theme.css"), Data(":root{--accent:#07f}".utf8))
        // The tab moves to another project: the origin no longer vouches for this canvas's project.
        currentProject = foreign
        XCTAssertEqual(code(try project.read("src/theme.css")), "project_foreign")
        currentProject = nil
        XCTAssertEqual(code(try project.list("")), "project_foreign", "a closed origin tab grants no project access")
        currentProject = mine; enabled = false
        XCTAssertEqual(code(try project.read("src/theme.css")), "canvas_disabled")
        enabled = true; roots[mine] = nil
        XCTAssertEqual(code(try project.read("src/theme.css")), "project_unavailable")
        roots[mine] = root
        XCTAssertEqual(try project.read("src/theme.css").count, 20, "access resumes only when every condition holds again")
        XCTAssertNil(control.projectAccess(canvasId: "other-canvas"))
    }
    func testBridgeExposesProjectFilesOnlyToTheReadyShellAndOnlyThroughBoundedCalls() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: state) }
        let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId: "i", generation: "g"))
        let storage = try CanvasStorage(root: state, authority: binding, canRead: { true }, canWrite: { true })
        var ready = true
        let bridge = CanvasBridge(binding: binding, storage: storage, validateAuthority: {}, didLoad: {}, canMutate: { ready })
        func message(_ method: String, _ payload: CanvasJSON) throws -> String {
            CanvasJSON.object([("transportVersion", .number(1)), ("canvasId", .string("canvas")), ("lease", try CanvasJSON.parse(JSONEncoder().encode(binding.lease))), ("method", .string(method)), ("payload", payload)]).json
        }
        XCTAssertThrowsError(try bridge.request(message("projectRead", .string("src/theme.css"))), "no access object, no project")
        bridge.projectAccess = access()
        let read = try CanvasJSON.parse(Data(bridge.request(message("projectRead", .string("src/theme.css"))).utf8))
        XCTAssertEqual(read["encoding"]?.text, "base64"); XCTAssertEqual(Data(base64Encoded: read["data"]?.text ?? ""), Data(":root{--accent:#07f}".utf8))
        let listing = try CanvasJSON.parse(Data(bridge.request(message("projectList", .string("src"))).utf8))
        XCTAssertEqual(listing["entries"]?.list?.compactMap { $0["name"]?.text }.sorted(), ["components", "theme.css"])
        XCTAssertThrowsError(try bridge.request(message("projectRead", .string("../outside/secret.txt"))))
        XCTAssertThrowsError(try bridge.request(message("projectRead", .number(3))))
        ready = false
        XCTAssertThrowsError(try bridge.request(message("projectRead", .string("src/theme.css"))), "not while the engine is not ready or Canvas is disabled")
    }

    // R3: the root is resolved once and then opened. A link substituted for the root or an ancestor in
    // between must be refused, never followed, and a replaced root directory must not be read as the project.
    private func evilTree() throws -> URL {
        let evil = root.deletingLastPathComponent().appendingPathComponent("evil")
        try FileManager.default.createDirectory(at: evil.appendingPathComponent("project/src"), withIntermediateDirectories: true)
        try Data("OUTSIDE-SENTINEL".utf8).write(to: evil.appendingPathComponent("project/src/theme.css"))
        return evil
    }
    func testRootSwappedForASymlinkAfterResolutionIsRefusedNotFollowed() throws {
        let evil = try evilTree()
        var swapped = false
        let hooks = CanvasProjectAccess.Hooks(afterRootResolved: { _ in
            guard !swapped else { return }; swapped = true
            let moved = self.root.deletingLastPathComponent().appendingPathComponent("project-moved")
            try? FileManager.default.moveItem(at: self.root, to: moved)
            try? FileManager.default.createSymbolicLink(at: self.root, withDestinationURL: evil.appendingPathComponent("project"))
        })
        let project = CanvasProjectAccess(root: { self.root }, hooks: hooks, authorize: {})
        XCTAssertNotNil(code(try project.read("src/theme.css")), "the substituted root must be refused")
        XCTAssertTrue(swapped)
    }
    func testAncestorSwappedForASymlinkAfterResolutionIsRefusedNotFollowed() throws {
        let evil = try evilTree()
        let base = root.deletingLastPathComponent()
        var swapped = false
        let hooks = CanvasProjectAccess.Hooks(afterRootResolved: { _ in
            guard !swapped else { return }; swapped = true
            let moved = base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + "-moved")
            try? FileManager.default.moveItem(at: base, to: moved)
            try? FileManager.default.createSymbolicLink(at: base, withDestinationURL: moved.appendingPathComponent("evil"))
        })
        let project = CanvasProjectAccess(root: { self.root }, hooks: hooks, authorize: {})
        let outcome = Result { try project.read("src/theme.css") }
        if case .success(let data) = outcome { XCTFail("read through a swapped ancestor: " + String(decoding: data, as: UTF8.self)) }
        // Put the tree back so tearDown removes everything it created.
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.moveItem(at: base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + "-moved"), to: base)
        _ = evil
    }
    func testRootReplacedByAnotherDirectoryAfterAuthorizationIsRefused() throws {
        let project = access()
        XCTAssertEqual(try project.read("src/theme.css"), Data(":root{--accent:#07f}".utf8))
        let moved = root.deletingLastPathComponent().appendingPathComponent("project-original")
        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("REPLACED".utf8).write(to: root.appendingPathComponent("src/theme.css"))
        XCTAssertEqual(code(try project.read("src/theme.css")), "project_unavailable", "a different directory at the authorized path is not the authorized root")
    }
    // R4: the total budget applies to the bytes actually read, whatever the metadata said.
    func testAFileGrowingAfterStatCannotExceedTheTotalByteBudget() throws {
        let grow = root.appendingPathComponent("src/grow.txt")
        try Data(repeating: 0x61, count: 8).write(to: grow)
        var grown = false
        let hooks = CanvasProjectAccess.Hooks(afterStat: { path in
            guard path == "src/grow.txt", !grown else { return }; grown = true
            if let handle = try? FileHandle(forWritingTo: grow) { handle.seekToEndOfFile(); handle.write(Data(repeating: 0x62, count: 40)); try? handle.close() }
        })
        let project = CanvasProjectAccess(root: { self.root }, limits: .init(maxFileBytes: 64, maxListEntries: 10, maxReads: 10, maxTotalBytes: 25), hooks: hooks, authorize: {})
        XCTAssertEqual(code(try project.read("src/grow.txt")), "project_limit", "48 bytes arrived against a 25 byte total budget")
        XCTAssertTrue(grown)
        // A refused read spends nothing: the full 25 bytes remain for honest reads.
        XCTAssertEqual(try project.read("src/theme.css").count, 20)
        XCTAssertEqual(code(try project.read("src/theme.css")), "project_limit", "20 + 20 exceeds 25")
    }
}
