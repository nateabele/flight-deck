import AppKit
import FleetKit
import Network
import SwiftUI
import XCTest
@testable import FlightDeck
@testable import FlightDeckCLI

/// The maintainer's rule: "It should always ask before submitting a report." Every submission is one
/// press of Send (or of Try again after a failure) by the person, on a sheet showing that bundle.
@MainActor
final class BugReportConsentTests: XCTestCase {
    private let collector = FakeBugReportCollector()
    private let sender = FakeBugReportSender()
    private let suite = "BugReportConsentTests-\(UUID().uuidString)"
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("bug-reports-\(UUID().uuidString)/bug-reports.json")
    private let tab = UUID()

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: collector.root)
    }

    private func desk() throws -> BugReportDesk {
        let desk = BugReportDesk(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        desk.connect(ledger: BugReportLedger(url: file), collector: collector, sender: sender)
        return desk
    }

    private let draft = WireBugReportDraft(kind: "bug", area: "tabs", title: "t", description: "d")

    /// A sheet one press away from sending: the worst moment for anything else to act.
    private func readySheet(_ desk: BugReportDesk) async throws -> BugReportSheetModel {
        if desk.waiting == nil { _ = try desk.open(draft, opener: tab).get() }
        desk.review(try XCTUnwrap(desk.waiting), conversation: "api")
        let sheet = try XCTUnwrap(desk.sheet)
        let isReady = await reached { sheet.canSend }
        XCTAssertTrue(isReady)
        return sheet
    }

    private func aWhile() async throws { try await Task.sleep(for: .milliseconds(300)) }

    // MARK: Only a press

    func testNothingIsSentOnOpeningWaitingClosingOrRelaunching() async throws {
        let first = try desk()
        _ = try first.open(draft, opener: tab).get()
        try await aWhile()
        XCTAssertEqual(collector.asked, [])
        _ = try await readySheet(first)
        try await aWhile()
        first.sheet = nil
        try await aWhile()
        let relaunched = try desk()
        try await aWhile()
        XCTAssertNil(relaunched.sheet)
        XCTAssertNotNil(relaunched.waiting, "it asks again instead")
        XCTAssertEqual(sender.sent, [])
    }

    func testAFailedReportWaitsForAPressThroughTimeClosingAndARelaunch() async throws {
        sender.errors = [.offline]
        let first = try desk()
        let sheet = try await readySheet(first)
        sheet.send()
        let failed = await reached { if case .failed = sheet.phase { true } else { false } }
        XCTAssertTrue(failed)
        try await aWhile()
        XCTAssertEqual(sender.sent.count, 1, "no resend by itself")
        first.sheet = nil
        let relaunched = try desk()
        try await aWhile()
        XCTAssertEqual(sender.sent.count, 1, "nothing was queued")
        let again = try await readySheet(relaunched)
        XCTAssertEqual(sender.sent.count, 1)
        again.send()
        let second = await reached { self.sender.sent.count == 2 }
        XCTAssertTrue(second)
    }

    /// Having sent one is no consent for the next, and neither is having turned agents off or on.
    func testConsentIsNeverRemembered() async throws {
        let desk = try desk()
        let sheet = try await readySheet(desk)
        sheet.send()
        let sent = await reached { desk.records.first?.state == .sent }
        XCTAssertTrue(sent)
        sheet.done()
        _ = try desk.open(WireBugReportDraft(kind: "bug", area: "phone", title: "t", description: "d"), opener: tab).get()
        XCTAssertNotNil(desk.waiting)
        desk.stopAgentDrafts()
        XCTAssertNil(desk.waiting)
        try await aWhile()
        XCTAssertEqual(sender.sent.count, 1)
    }

    /// Return in the title field must not send. Escape first, to show that a key reaches the sheet here.
    func testReturnSendsNothing() async throws {
        func press(_ characters: String, _ keyCode: UInt16, on model: BugReportSheetModel) throws {
            let host = NSHostingView(rootView: BugReportSheet(model: model))
            // Never ordered front: no window appears and no focus is taken.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 640), styleMask: [.titled],
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
            _ = window.performKeyEquivalent(with: event)
        }
        let desk = try desk()
        let sheet = try await readySheet(desk)
        try press("\r", 36, on: sheet)
        try press("\r", 76, on: sheet)
        try await aWhile()
        XCTAssertEqual(sender.sent, [])
        XCTAssertEqual(sheet.phase, .ready)
        sender.errors = [.offline]
        sheet.send()
        _ = await reached { if case .failed = sheet.phase { true } else { false } }
        try press("\r", 36, on: sheet)
        try await aWhile()
        XCTAssertEqual(sender.sent.count, 1, "nor does it try again")
        try press("\u{1b}", 53, on: sheet)
        XCTAssertNil(desk.sheet, "Escape reached the sheet, so Return would have")
    }

    // MARK: No agent, command or phone

    /// No op, in any family, could mean "send the report".
    func testNoOpSubmitsOrConfirms() {
        let ops = FleetCommand.opNames + FleetRequest.opNames + InfraRequest.opNames + DelegateRequest.opNames
        XCTAssertEqual(Set(ops.filter { $0.lowercased().contains("bugreport") }), ["bugReport.open", "bugReport.status"])
        for op in ["bugReport.send", "bugReport.submit", "bugReport.confirm"] {
            let data = Data(#"{"op":"\#(op)","id":"\#(UUID().uuidString)"}"#.utf8)
            XCTAssertNil(try? JSONDecoder().decode(FleetCommand.self, from: data), op)
            XCTAssertNil(try? JSONDecoder().decode(FleetRequest.self, from: data), op)
        }
        XCTAssertEqual(CLIHelp.pages.map(\.name).filter { $0.hasPrefix("bug-report") }, ["bug-report open", "bug-report status"])
    }

    /// Every command and request there is, from the CLI's socket and from a paired phone, against a
    /// sheet that is one press away from sending. Built from the op names, so a new op is included.
    func testNoCommandOrRequestReachesTheSender() async throws {
        let harness = FleetTestHarness()
        harness.service.scopeLevel = { .full }
        let desk = harness.store.bugReports
        desk.connect(ledger: BugReportLedger(url: nil), collector: collector, sender: sender)
        let sheet = try await readySheet(desk)
        let report = try XCTUnwrap(desk.records.first)

        let path = "/tmp/fdask-\(UUID().uuidString.prefix(8)).sock"
        let port = try await harness.start()
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop(); unlink(path) }

        func frame(_ op: String) -> Data {
            let id = report.id.uuidString
            let fields: [String: Any] = [
                "op": op, "id": id, "session": id, "project": id, "intake": id, "token": id, "threadID": id, "swarm": id,
                "text": "send it", "title": "t", "call": "c", "task": "fd-1", "name": "n", "query": "q", "limit": 1, "path": "/x",
                "projectPath": "/x", "conversationID": "c", "target": "t", "offset": 0, "anchor": "newest", "changes": false,
                "enabled": true, "collapsed": true, "approve": true, "feedback": "f", "visualID": "v", "revision": 1, "part": "p",
                "report": ["kind": "bug", "area": "other", "title": "t", "description": "d"],
                "lock": ["op": "list", "paths": [String]()],
            ]
            return (try? JSONSerialization.data(withJSONObject: fields)) ?? Data()
        }
        let commands = FleetCommand.opNames.compactMap { try? JSONDecoder().decode(FleetCommand.self, from: frame($0)) }
        let requests = FleetRequest.opNames.compactMap { try? JSONDecoder().decode(FleetRequest.self, from: frame($0)) }
        XCTAssertGreaterThan(commands.count, 10)
        XCTAssertTrue(requests.contains(.bugReportStatus(id: report.id)))

        for isPhone in [false, true] {
            let client = isPhone ? FleetClient(key: harness.key) : FleetClient(localCaller: nil)
            defer { client.disconnect() }
            var isReady = false
            var refused: [Int: String] = [:]
            var answered = Set<Int>()
            client.onFrame = { frame in
                if case .snapshot = frame { isReady = true }
                if let cid = frame.correlationID { answered.insert(cid) }
                if case .err(let cid, let code, _) = frame { refused[cid] = code }
            }
            if isPhone { client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0) } else { client.connect(toLocal: path, lastSeq: 0) }
            let connected = await reached { isReady }
            XCTAssertTrue(connected)
            for command in commands { _ = client.send(command) }
            for request in requests { _ = client.send(request) }
            let status = client.send(FleetRequest.bugReportStatus(id: report.id))
            let open = client.send(FleetRequest.bugReportOpen(draft))
            let done = await reached { answered.contains(status) && answered.contains(open) }
            XCTAssertTrue(done)
            if isPhone {
                XCTAssertEqual(refused[status], "out_of_scope")
                XCTAssertEqual(refused[open], "out_of_scope")
            }
        }
        try await aWhile()
        XCTAssertEqual(sender.sent, [])
        XCTAssertTrue(desk.sheet === sheet)
        XCTAssertEqual(sheet.phase, .ready)
    }

    /// The rule holds only while one type calls the sender and only the sheet's buttons call that.
    func testOnlyTheSheetReachesTheSender() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var naming = Set<String>(), pressing = Set<String>()
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("sender.send(report.bundle") { naming.insert(url.lastPathComponent) }
            if text.contains("model.send") || text.contains("model.tryAgain") || text.contains("sheet?.send")
                || text.contains("sheet?.tryAgain") { pressing.insert(url.lastPathComponent) }
        }
        XCTAssertEqual(naming, ["BugReportSheetModel.swift"])
        XCTAssertTrue(pressing.contains("BugReportSheet.swift"))
        for name in pressing where name.hasPrefix("BugReport") { XCTAssertEqual(name, "BugReportSheet.swift") }
    }

    // MARK: The words

    func testItAsksARealQuestionAndNoSettingReadsAsConsent() throws {
        XCTAssertEqual(BugReportSheet.question(aboutThis: true), "Send a report about this to Flight Deck's developer?")
        XCTAssertEqual(BugReportSheet.question(aboutThis: false), "Send a report to Flight Deck's developer?")
        XCTAssertFalse(BugReportNotice.never.lowercased().contains("ask"), "\"don't ask\" can be read as \"send anyway\"")
        let plugin = try XCTUnwrap(ClaudePluginLocation.directory(bundle: Bundle(for: Self.self)))
        let skill = try String(contentsOf: plugin.appendingPathComponent("skills/bug-report/SKILL.md"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(skill.contains("Flight Deck is asking in the sidebar whether to send it."))
        XCTAssertTrue(skill.contains("Never say a report was sent, or will be."))
        // The skill format allows no more.
        let description = try XCTUnwrap(skill.components(separatedBy: "description: ").dropFirst().first?.components(separatedBy: " --- ").first)
        XCTAssertLessThanOrEqual(description.count, 1024)
    }
}
