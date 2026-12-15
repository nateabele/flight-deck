import AppKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// Each state of the sheet and the notice laid out in a hosting view, so none crashes or collapses.
/// `FD_BUG_REPORT_RENDER_DIR` also writes PNGs. No window is ever shown.
@MainActor
final class BugReportViewTests: XCTestCase {
    private let collector = FakeBugReportCollector()
    private let sender = FakeBugReportSender()

    override func tearDown() async throws { try? FileManager.default.removeItem(at: collector.root) }

    private func model(agent: Bool = true) -> BugReportSheetModel {
        let draft = agent
            ? BugReportDraft(kind: .bug, area: .tabs, title: "A closed tab came back after a relaunch",
                             description: "I closed the tab “api” and quit. After the relaunch it was open again.\n\nExpected: it stays closed.",
                             session: UUID())
            : BugReportDraft(kind: .bug, area: .other, title: "", description: "")
        collector.files = [
            BugReportFile(name: "about.json", bytes: 812, why: "The versions of Flight Deck and macOS."),
            BugReportFile(name: "flight-deck.log", bytes: 182_400, why: "What Flight Deck wrote down in the last hour."),
            BugReportFile(name: "tabs.json", bytes: 4_100, why: "Which tabs are open and their state, without their text."),
        ]
        return BugReportSheetModel(draft: draft, record: agent ? UUID() : nil, conversation: agent ? "api" : nil,
                                   writer: agent ? "the agent in “api”" : nil,
                                   about: agent ? "About: tab “api”, planning request “Move billing to the new provider”" : nil,
                                   offer: agent ? nil : .init(title: "A closed tab came back", writer: "the agent in “api”", open: {}),
                                   collector: collector, sender: sender, settle: .zero)
    }

    private func states() async -> [(String, BugReportSheetModel)] {
        var states: [(String, BugReportSheetModel)] = []
        let ready = model()
        _ = await reached { ready.phase == .ready }
        states.append(("ready", ready))

        let transcript = model()
        transcript.draft.includesTranscript = true
        _ = await reached { transcript.phase == .ready }
        states.append(("ready-conversation", transcript))

        collector.mask = { $0.replacingOccurrences(of: "“api”", with: "project-2") }
        let masked = model()
        _ = await reached { masked.phase == .ready }
        states.append(("ready-masked", masked))
        collector.mask = { $0 }

        let help = model(agent: false)
        _ = await reached { help.phase == .ready }
        states.append(("help-empty", help))

        let sent = model()
        _ = await reached { sent.phase == .ready }
        sent.send()
        _ = await reached { if case .sent = sent.phase { true } else { false } }
        states.append(("sent", sent))

        sender.errors = [.refused("Too many reports from this address. Please try again in an hour.")]
        let failed = model()
        _ = await reached { failed.phase == .ready }
        failed.send()
        _ = await reached { if case .failed = failed.phase { true } else { false } }
        states.append(("failed", failed))

        sender.isGated = true
        let sending = model()
        _ = await reached { sending.phase == .ready }
        sending.send()
        states.append(("sending", sending))

        collector.isGated = true
        states.append(("collecting", model()))
        return states
    }

    private func notice(_ kind: BugReportDraft.Kind, count: Int) -> BugReportNotice {
        BugReportNotice(kind: kind, title: "A closed tab came back after a relaunch", writer: "the agent in “api”", count: count,
                        onReview: {}, onDecline: {}, onNever: {})
    }

    func testEveryStateLaysOut() async {
        for (name, model) in await states() {
            let host = NSHostingView(rootView: BugReportSheet(model: model))
            XCTAssertEqual(host.fittingSize.width, 460, name)
            XCTAssertGreaterThan(host.fittingSize.height, name == "sent" ? 80 : 400, name)
        }
        let host = NSHostingView(rootView: notice(.bug, count: 2).frame(width: 200))
        XCTAssertGreaterThan(host.fittingSize.height, 60)
        // The sidebar's least width is 200, less the slot's 8 on each side. Both answers in full.
        let answers = NSHostingView(rootView: HStack(spacing: 8) {
            Button(BugReportNotice.review) {}
            Button("Don't send") {}
            Image(systemName: "ellipsis.circle")
        }.controlSize(.small))
        XCTAssertLessThanOrEqual(answers.fittingSize.width + 16, 200 - 16)
        collector.release()
        sender.release()
    }

    /// The notice's button sends nothing, so it does not say "send", to the eye or to VoiceOver.
    func testTheNoticesButtonSaysReview() throws {
        XCTAssertEqual(BugReportNotice.review, "Review…")
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../Sources/FlightDeck/BugReport/BugReportNotice.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(source.contains(".accessibilityLabel(\"Review the report\")"))
    }

    /// The box hides its scroll bar, so text below the fold is announced.
    func testTheSheetSaysWhenTheDescriptionContinues() {
        XCTAssertFalse(BugReportSheet.continues("I closed the tab.\n\nIt came back."))
        XCTAssertTrue(BugReportSheet.continues(Array(repeating: "line", count: 9).joined(separator: "\n")))
        XCTAssertTrue(BugReportSheet.continues(String(repeating: "a longer sentence ", count: 60)))
    }

    /// It says where everything goes, the email included, which is not deleted with the files.
    func testWhereItGoesIsTheWholeTruth() {
        XCTAssertEqual(BugReportSheet.destination, "The files go to a private store and are deleted after 90 days. Your words and email address are also emailed to Flight Deck's developer.")
        XCTAssertTrue(BugReportSheet.afterword(.init(reference: "FD-K7M2XQ4R", expires: nil)).hasSuffix("Its files are deleted after 90 days."))
    }

    func testRenderTheStates() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_BUG_REPORT_RENDER_DIR"] else {
            throw XCTSkip("set FD_BUG_REPORT_RENDER_DIR to render the bug report PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let states = await states()
        for (label, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (name, model) in states {
                try draw(BugReportSheet(model: model), to: out.appendingPathComponent("sheet-\(name)-\(label).png"), appearance)
            }
            try draw(notice(.bug, count: 1).padding(8).frame(width: 240), to: out.appendingPathComponent("notice-bug-\(label).png"), appearance)
            try draw(notice(.struggle, count: 2).padding(8).frame(width: 200), to: out.appendingPathComponent("notice-struggle-narrow-\(label).png"), appearance)
        }
        collector.release()
        sender.release()
    }

    /// `PlanningRender` orders its window front, off screen; this one's window is never shown at all.
    private func draw(_ view: some View, to url: URL, _ appearance: NSAppearance.Name) throws {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
