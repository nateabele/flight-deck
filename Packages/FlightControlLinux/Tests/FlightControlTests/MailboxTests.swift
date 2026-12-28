import Foundation
import XCTest
@testable import FlightDeck

final class MailboxTests: XCTestCase {
    private var root: URL!
    private var mailbox: Mailbox!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mailbox-\(UUID().uuidString)")
        mailbox = try Mailbox(state: root)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func post(_ task: String, before: String? = nil, at: Date = Date()) throws {
        try mailbox.post(.init(id: task + "-job", kind: .task, task: task, title: task, project: "/p", worktree: "/w", prompt: "", createdAt: at, before: before))
    }

    func testASentBackTaskGoesFirstToTheWorkerThatDidIt() throws {
        let start = Date(timeIntervalSinceNow: -1)
        try post("new", at: start.addingTimeInterval(-10))
        try post("fix", before: "ann", at: start)
        XCTAssertEqual(try mailbox.take(as: "bob")?.task, "new", "the older one, and not the one kept for ann")
        XCTAssertNil(try mailbox.take(as: "cid"))
        XCTAssertEqual(try mailbox.take(as: "ann")?.task, "fix")
    }

    func testItsWorkersOwnTaskComesBeforeAnOlderOne() throws {
        try post("new", at: Date(timeIntervalSinceNow: -30))
        try post("fix", before: "ann")
        XCTAssertEqual(try mailbox.take(as: "ann")?.task, "fix")
    }

    func testAnybodyGetsItOnceItsWorkerDoesNotCome() throws {
        try post("fix", before: "ann")
        XCTAssertNil(try mailbox.take(as: "bob"))
        XCTAssertEqual(try mailbox.take(as: "bob", now: Date(timeIntervalSinceNow: Mailbox.keptFor + 1))?.task, "fix")
    }

    func testItIsNotKeptForAWorkerThatHasOtherWork() throws {
        try post("new")
        XCTAssertEqual(try mailbox.take(as: "ann")?.task, "new")
        try post("fix", before: "ann")
        XCTAssertEqual(try mailbox.take(as: "bob")?.task, "fix")
    }

    func testTheLastWorkerOnATaskIsKnown() throws {
        XCTAssertNil(mailbox.lastWorker(on: "a"))
        try post("a")
        _ = try mailbox.take(as: "ann")
        mailbox.archive(try mailbox.finish("a", .init(ok: true)))
        XCTAssertEqual(mailbox.lastWorker(on: "a"), "ann")
    }
}
