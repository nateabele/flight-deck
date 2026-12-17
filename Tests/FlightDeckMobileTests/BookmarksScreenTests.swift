import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// The bookmarks list and reader over a real socket: what the phone sends, and when it shows any
/// of this at all. Drawn to `DerivedData/bookmark-renders-ios` when a `.render` file sits there.
@MainActor
final class BookmarksScreenTests: XCTestCase {
    private var server: FleetSocketServer!
    private let log = Log()

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var commands: [FleetCommand] = [], reads: [String?] = []
        func add(_ command: FleetCommand) { lock.withLock { commands.append(command) } }
        func read(_ path: String?) { lock.withLock { reads.append(path) } }
        var sent: [FleetCommand] { lock.withLock { commands } }
        var asked: [String?] { lock.withLock { reads } }
    }

    override func tearDown() async throws { server?.stop(); server = nil }

    private static let markdown = """
        # Query composition options

        There are three ways to combine filters from separate callers. Option B changes the fewest call sites.

        | Option | What changes | Main cost |
        |---|---|---|
        | A. Nested queries | The builder only | Harder to read plans |
        | B. Shared fragments | Builder and four callers | One new type |

        ## Why not stored views

        They move a decision callers make today into the schema.
        """

    private static func row(_ title: String, _ files: [String], hours: Double, new: Bool = false, kept: Bool = false,
                            copy: Bool = false, days: Double? = 14, session: String = "Query engine audit") -> WireBookmark {
        let at = Date().addingTimeInterval(-hours * 3_600)
        return WireBookmark(id: UUID(), title: title, files: files, projectName: "larkspur", projectPath: "/p/larkspur", sessionTitle: session,
                            conversationID: UUID().uuidString, producedAt: at, isNew: new, isKept: kept,
                            expiresAt: days.map { Date().addingTimeInterval($0 * 86_400) }, isSavedCopy: copy)
    }

    private static let rows = [
        row("Query composition options", ["/p/larkspur/audits/options.md", "/p/larkspur/audits/options.pdf"], hours: 0.5, new: true),
        row("Support assistant mockup", ["/p/larkspur/mockups/support.html"], hours: 0.8, new: true),
        row("Read-path audit", ["/p/larkspur/audits/read-path.md"], hours: 60, kept: true, days: nil),
        row("Evergreen CLIs report", ["/tmp/evergreen.md"], hours: 90, copy: true, session: "CLI updates"),
        row("Dependency advisories", ["/p/larkspur/reports/advisories.md"], hours: 300, days: 1.5),
    ]

    private func connected(_ bookmarks: [WireBookmark]?) async throws -> FleetModel {
        let key = FleetDeviceKey.mint(), log = log
        let server = FleetSocketServer()
        self.server = server
        let fleet = FleetSnapshot(projects: [WireProject(id: UUID(), name: "larkspur", path: "/p/larkspur",
            sessions: [WireSession(id: UUID(), title: "Query engine audit", agent: "claude")])], bookmarks: bookmarks)
        server.onHello = { _, _ in [.snapshot(seq: 0, fleet: fleet, reason: .initial)] }
        server.onCommand = { _, cid, command, reply in log.add(command); reply(.ack(cid: cid)) }
        server.onRequest = { _, cid, request, reply in
            guard case .bookmarkRead(_, let path, let offset, _, _) = request else { return }
            log.read(path)
            let data = Data(Self.markdown.utf8)
            reply(.fileChunk(cid: cid, WireFileChunk(path: path ?? "/p/a.md", size: Int64(data.count), offset: offset, data: data.dropFirst(Int(offset)))))
        }
        let port = try await server.start(keys: [key], port: nil)
        let store = InMemoryPairedMacStore()
        store.save(PairedMac(key: key, macName: "Studio", serviceName: "bookmark-tests._flightdeck._tcp", endpoints: ["127.0.0.1:\(port.rawValue)"]))
        let model = FleetModel(store: store)
        try await wait { !model.fleet.projects.isEmpty }
        return model
    }

    private func wait(_ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done())
    }

    func testEveryActionReachesTheMac() async throws {
        let model = try await connected(Self.rows), id = Self.rows[0].id
        model.actOnBookmark(id, .opened)
        model.actOnBookmark(id, .keep)
        model.removeBookmark(id)
        XCTAssertEqual(model.removedBookmark, id)
        model.restoreBookmark(id)
        XCTAssertNil(model.removedBookmark)
        try await wait { log.sent.count == 4 }
        XCTAssertEqual(log.sent, [.opened, .keep, .remove, .restore].map { .bookmark(id: id, action: $0) })
    }

    func testAnOlderMacIsSentNothingItCannotRead() async throws {
        let model = try await connected(nil), id = UUID()
        model.actOnBookmark(id, .opened)
        var failure: FleetRequestError?
        model.readBookmark(id, path: nil, offset: 0, limit: 1, maxPixel: nil) { if case .failure(let e) = $0 { failure = e } }
        XCTAssertEqual(failure, .disconnected)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(log.sent, [])
    }

    func testADocumentIsReadByBookmarkWithNoSession() async throws {
        let model = try await connected(Self.rows)
        let reader = BookmarkFileReader(id: Self.rows[0].id, model: model)
        guard case .success(let url) = await reader.download("/p/larkspur/audits/options.md") else { return XCTFail("no file") }
        XCTAssertEqual(url.lastPathComponent, "options.md")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), Self.markdown)
        XCTAssertEqual(log.asked, ["/p/larkspur/audits/options.md"])
    }

    func testDraw() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DerivedData/bookmark-renders-ios", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".render").path), "touch DerivedData/bookmark-renders-ios/.render to draw")
        let model = try await connected(Self.rows)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let suffix = style == .light ? "light" : "dark"
            model.path = NavigationPath()
            try await draw(FleetListScreen(model: model), style, to: folder.appendingPathComponent("sessions-\(suffix).png"))
            model.path.append(BookmarkRoute.list)
            try await draw(FleetListScreen(model: model), style, to: folder.appendingPathComponent("list-\(suffix).png"))
            for (at, name) in [(0, "document"), (3, "saved-copy")] {
                model.path = NavigationPath([BookmarkRoute.document(Self.rows[at].id)])
                try await draw(FleetListScreen(model: model), style, to: folder.appendingPathComponent("\(name)-\(suffix).png"))
            }
        }
    }

    private func draw(_ view: some View, _ style: UIUserInterfaceStyle, to file: URL) async throws {
        let size = CGSize(width: 393, height: 852)
        let controller = UIHostingController(rootView: view)
        controller.overrideUserInterfaceStyle = style
        controller.view.frame = CGRect(origin: .zero, size: size)
        let window = UIWindow(frame: controller.view.frame)
        window.rootViewController = controller
        window.overrideUserInterfaceStyle = style
        window.isHidden = false
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
        }
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: file)
        window.isHidden = true
    }
}
