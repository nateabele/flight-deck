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
        desk.connect(ledger: BugReportLedger(url: file), collector: self.collector, sender: sender)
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
        func press(_ characters: String, _ keyCode: UInt16, on model: BugReportSheetModel) async throws {
            let host = NSHostingView(rootView: BugReportSheet(model: model))
            // Never ordered front: no window appears and no focus is taken.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 640), styleMask: [.titled],
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            // The sheet has only just come up. A key pressed while its button is off would prove nothing.
            try await aWhile()
            let isOn = await reached { model.canSend || model.canTryAgain }
            XCTAssertTrue(isOn)
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
            _ = window.performKeyEquivalent(with: event)
        }
        let desk = try desk()
        let sheet = try await readySheet(desk)
        try await press("\r", 36, on: sheet)
        try await press("\r", 76, on: sheet)
        try await aWhile()
        XCTAssertEqual(sender.sent, [])
        XCTAssertEqual(sheet.phase, .ready)
        XCTAssertTrue(sheet.canSend)
        sender.errors = [.offline]
        sheet.send()
        _ = await reached { sheet.canTryAgain }
        try await press("\r", 36, on: sheet)
        try await aWhile()
        XCTAssertEqual(sender.sent.count, 1, "nor does it try again")
        try await press("\u{1b}", 53, on: sheet)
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

    /// Every command and request there is, `infra.*`, `delegate.*` and `recipe.*` among them, from the
    /// CLI's socket and from a paired phone, against a sheet that is one press away from sending. Built
    /// from the op names, so a new op is included.
    func testNoCommandOrRequestReachesTheSender() async throws {
        let harness = FleetTestHarness()
        harness.service.scopeLevel = { .full }
        // With neither service these answer "unavailable": `infra.up` must not reach anyone's cloud.
        XCTAssertNil(harness.service.infra)
        XCTAssertNil(harness.service.delegation)
        let desk = harness.store.bugReports
        desk.connect(ledger: BugReportLedger(url: nil), collector: self.collector, sender: sender)
        let sheet = try await readySheet(desk)
        let report = try XCTUnwrap(desk.records.first)

        let path = "/tmp/fdask-\(UUID().uuidString.prefix(8)).sock"
        let port = try await harness.start()
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop(); unlink(path) }

        // Every op there is, so one that could not be built here cannot be the one that sends.
        let commands = try FleetCommand.opNames.map { try Self.decoded(FleetCommand.self, $0, report.id) }
        let names = FleetRequest.opNames + InfraRequest.opNames + DelegateRequest.opNames
        let requests = try names.map { try Self.decoded(FleetRequest.self, $0, report.id) }
        XCTAssertEqual(commands.count, FleetCommand.opNames.count)
        XCTAssertEqual(requests.filter { if case .infra = $0 { true } else { false } }.count, InfraRequest.opNames.count)
        XCTAssertEqual(requests.filter { if case .delegate = $0 { true } else { false } }.count, DelegateRequest.opNames.count)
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
            let family = [client.send(FleetRequest.infra(.list(orphans: false))), client.send(FleetRequest.delegate(.ps))]
            let status = client.send(FleetRequest.bugReportStatus(id: report.id))
            let open = client.send(FleetRequest.bugReportOpen(draft))
            let done = await reached { answered.contains(status) && answered.contains(open) }
            XCTAssertTrue(done)
            let familyDone = await reached { family.allSatisfy { answered.contains($0) } }
            XCTAssertTrue(familyDone, "the sends above reached their handlers")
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

    /// `op` with every field it needs, each found by asking the decoder what is missing, so that a
    /// new op is covered the day it is added.
    private static func decoded<T: Decodable>(_ type: T.Type, _ op: String, _ id: UUID) throws -> T {
        var frame: [String: Any] = ["op": op, "id": id.uuidString, "text": "send it", "approve": true, "anchor": "latest", "path": "/x", "projectPath": "/x",
                                    "report": ["kind": "bug", "area": "other", "title": "t", "description": "d"]]
        // What a field may be, tried in turn.
        let values: [Any] = [id.uuidString, 1, true, [Any](), [String: Any](), "list", "latest", "approve", "option", "show", "keep", "2026-12-15T09:00:00.000Z"]
        var tried: [String: Int] = [:]
        func set(_ path: [String], _ value: Any, in object: [String: Any]) -> [String: Any] {
            var object = object
            if path.count == 1 { object[path[0]] = value } else if let head = path.first {
                object[head] = set(Array(path.dropFirst()), value, in: object[head] as? [String: Any] ?? [:])
            }
            return object
        }
        var last: (any Error)?
        for _ in 0..<400 {
            do { return try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: frame)) } catch let error as DecodingError {
                last = error
                let path: [any CodingKey] = switch error {
                case .keyNotFound(let key, let context): context.codingPath + [key]
                case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context): context.codingPath
                @unknown default: []
                }
                let names = path.map(\.stringValue), key = names.joined(separator: "."), next = tried[key, default: 0]
                guard !names.isEmpty, next < values.count else { throw error }
                tried[key] = next + 1
                frame = set(names, values[next], in: frame)
            }
        }
        throw try XCTUnwrap(last)
    }

    /// The rule holds only while one type calls the sender and only the sheet's buttons call that.
    /// Each list is all the files there are, in the app, the CLI, the daemons and the phone.
    func testOnlyTheSheetReachesTheSender() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        var code: [String: String] = [:]
        for folder in ["Sources", "Packages"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let found as URL in files where found.pathExtension == "swift" && !found.path.contains("/.build/") {
                // `/tmp` is a link, and a checkout there is listed by either name.
                let url = found.resolvingSymlinksInPath()
                let text = try String(contentsOf: url, encoding: .utf8)
                // Nothing below can match without one of these, and the app's other files are 20 MB.
                let isRelevant = ["ugReport", "bug-report", "sender", "model", "sheet"].contains(where: text.contains)
                // The whole path, or two files of one name would be one file here.
                code[String(url.path.dropFirst(root.path.count + 1))] = !isRelevant ? "" : text
                    .replacingOccurrences(of: "(?m)^\\s*//.*$", with: "", options: .regularExpression)
            }
        }
        XCTAssertGreaterThan(code.count, 500)
        func files(_ pattern: String) -> Set<String> {
            Set(code.filter { $0.value.range(of: pattern, options: .regularExpression) != nil }.keys.map { $0.replacingOccurrences(of: "Sources/FlightDeck/BugReport/", with: "") })
        }
        XCTAssertEqual(files(#"\bBugReportSending\b"#), ["BugReport.swift", "BugReportDesk.swift", "BugReportSender.swift", "BugReportSheetModel.swift", "BugReportWiring.swift"])
        XCTAssertEqual(files(#"\bBugReportSender\b"#), ["BugReportSender.swift", "BugReportWiring.swift"])
        XCTAssertEqual(files(#"\bBugReportWiring\b"#), ["BugReportWiring.swift", "Sources/FlightDeck/FlightDeckApp.swift"])
        XCTAssertEqual(files(#"flightdeckapp\.dev/bug-report"#), ["BugReportSender.swift"])
        // Who may hold a sheet's model, and what each does with it.
        XCTAssertEqual(files(#"\bBugReportSheetModel\b"#), ["BugReportDesk.swift", "BugReportSheet.swift", "BugReportSheetModel.swift"])
        XCTAssertEqual(files(#"\bsender\s*\.\s*send\b"#), ["BugReportSheetModel.swift"])
        // Other models have a `send` as well. Their files never name a report.
        let press = #"\b(\w+\.)*(model|sheet)\??\s*\.\s*(send|tryAgain|submit)\b"#
        let unrelated: Set<String> = ["Sources/FlightDeck/Intake/Planning/Threads/ThreadPanel.swift", "Sources/FlightDeckMobile/PromptComposer.swift",
                                      "Sources/FlightDeckMobile/SessionTimelineScreen.swift"]
        XCTAssertEqual(files(press).subtracting(unrelated), ["BugReportSheet.swift"])
        XCTAssertEqual(files(#"ugReport"#).intersection(unrelated), [])
        // Who may name the desk, and all they may do with it: a local name for it, or a way on to its
        // sheet, would be a way to Send.
        XCTAssertEqual(files(#"\bbugReports\b"#), Set(["BugReportNotice.swift"]).union(["Fleet/FleetService", "FlightDeckApp", "RootView", "SessionSidebar", "SessionStore"].map { "Sources/FlightDeck/\($0).swift" }))
        let uses = try NSRegularExpression(pattern: #"\bbugReports\b(?!\.(?:open|status|connect|reportFromHelp)\(|, onDismiss: refocusTerminal\)|\)\)| = BugReportDesk\(\)\n)"#)
        for (name, text) in code {
            let range = NSRange(text.startIndex..., in: text)
            XCTAssertNil(uses.firstMatch(in: text, range: range).map { (text as NSString).substring(with: NSRange(location: $0.range.location, length: min(60, range.length - $0.range.location))) }, name)
        }
        XCTAssertEqual(files(#"\bBugReportDesk\b"#), ["BugReportDesk.swift", "BugReportNotice.swift", "Sources/FlightDeck/Fleet/FleetService.swift", "Sources/FlightDeck/SessionStore.swift"])

        func count(_ pattern: String, _ name: String) throws -> Int {
            let text = try XCTUnwrap(code["Sources/FlightDeck/BugReport/\(name)"])
            return try NSRegularExpression(pattern: pattern).numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        }
        XCTAssertEqual(try count(#"sender\.send\("#, "BugReportSheetModel.swift"), 1)
        XCTAssertEqual(try count(#"(?<!func )\bsubmit\(\)"#, "BugReportSheetModel.swift"), 2, "from send() and tryAgain()")
        XCTAssertEqual(try count(#"model\.send\(\)"#, "BugReportSheet.swift"), 1)
        XCTAssertEqual(try count(#"model\.tryAgain\(\)"#, "BugReportSheet.swift"), 1)
        XCTAssertEqual(try count(#"\bsend\(|tryAgain|submit"#, "BugReportDesk.swift"), 0)
    }

    // MARK: What is sent is what is shown

    /// Someone deletes a file in the Finder and presses Send: the real collector, so a real folder.
    func testAFileDeletedInTheFinderIsNeverSent() async throws {
        let fixture = try BugReportFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var draft = BugReportFixture.draft()
        draft.title = "A task is stuck"; draft.description = "It never starts."
        let sheet = BugReportSheetModel(draft: draft, record: nil, conversation: nil,
                                        collector: fixture.collector(), sender: sender, settle: .zero)
        let isReady = await reached(15) { sheet.canSend }
        guard isReady else { return XCTFail("\(sheet.phase)") }
        try FileManager.default.removeItem(at: try XCTUnwrap(sheet.directory).appendingPathComponent("intake-plan.md"))
        sheet.send()
        guard sheet.phase != .sending else { return XCTFail("sent what they deleted") }
        let again = await reached(15) { sheet.canSend }
        XCTAssertTrue(again)
        XCTAssertEqual(sender.sent, [])
        XCTAssertFalse(sheet.files.contains { $0.name == "intake-plan.md" })
        sheet.send()
        let sent = await reached { self.sender.sent.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertFalse(sender.sent[0].bundle.files.contains { $0.name == "intake-plan.md" })
        sheet.putAway()
    }

    /// While it goes out the boxes are plain text: a disabled text box keeps the keys it has.
    func testNoTextBoxIsLeftWhileItIsBeingSent() async throws {
        func boxes(_ view: NSView) -> Int {
            ((view as? NSTextView)?.isEditable == true || (view as? NSTextField)?.isEditable == true ? 1 : 0) + view.subviews.reduce(0) { $0 + boxes($1) }
        }
        func shown(_ model: BugReportSheetModel) -> Int {
            let host = NSHostingView(rootView: BugReportSheet(model: model))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            return boxes(host)
        }
        let desk = try desk()
        let sheet = try await readySheet(desk)
        XCTAssertEqual(shown(sheet), 3)
        let canSend = await reached { sheet.canSend }
        XCTAssertTrue(canSend)
        sender.isGated = true
        sheet.send()
        XCTAssertEqual(sheet.phase, .sending)
        XCTAssertEqual(shown(sheet), 0)
        sheet.cancelSending()
        let stopped = await reached { sheet.phase == .ready }
        XCTAssertTrue(stopped)
        XCTAssertEqual(shown(sheet), 3)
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
        XCTAssertTrue(skill.contains("Only when `open` printed an id."))
        // The skill format allows no more.
        let description = try XCTUnwrap(skill.components(separatedBy: "description: ").dropFirst().first?.components(separatedBy: " --- ").first)
        XCTAssertLessThanOrEqual(description.count, 1024)
    }
}
