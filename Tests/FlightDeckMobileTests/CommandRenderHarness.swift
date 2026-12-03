import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Draws slash commands as the phone shows them: command rows in the timeline (with folded
/// output, bare, and a skill's), long output standing alone, and the composer's completion
/// list. **Not a test; it asserts nothing**, as `OutboxRetryRenderHarness`. Skipped unless
/// `RENDER_COMMANDS` is an absolute output directory, or an empty `.render` file exists in
/// `DerivedData/command-renders-ios`.
@MainActor
final class CommandRenderHarness: XCTestCase {
    private final class Fleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
        func timelinePage(_ request: FleetRequest,
                          then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void) {}
        func markRead(_ id: UUID) {}
        func sendPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func answerPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func viewing(_ session: UUID?) {}
    }

    private var directory: URL? {
        if let value = ProcessInfo.processInfo.environment["RENDER_COMMANDS"], value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        let marked = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("DerivedData/command-renders-ios", isDirectory: true)
        return FileManager.default.fileExists(atPath: marked.appendingPathComponent(".render").path) ? marked : nil
    }

    private func notice(_ id: String, _ tool: String, _ text: String) -> TimelineItem {
        TimelineItem(id: id, kind: .systemNotice, status: .complete,
                     body: .init(text: text, tool: tool), at: "2026-12-03T13:46:54.633Z")
    }

    func testDrawCommands() throws {
        try XCTSkipUnless(directory != nil, "set RENDER_COMMANDS to draw command rows")
        let directory = self.directory!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let items = [
            TimelineItem(id: "0#0", kind: .userTurn, status: .complete,
                         body: .init(text: "Let's call this one something useful."), at: "2026-12-03T13:46:50.000Z"),
            notice("1#0", "command-name", "/rename Phone Commands"),
            notice("2#0", "local-command-stdout", "Session renamed to: Phone Commands"),
            notice("3#0", "command-name", "/closeout"),
            TimelineItem(id: "4#0", kind: .assistantText, status: .complete,
                         body: .init(text: "Closing out: committing and merging."), at: "2026-12-03T13:47:10.000Z"),
            notice("5#0", "command-name", "/context"),
            notice("6#0", "local-command-stdout", (1...16).map { "row \($0)   \(String(repeating: "█", count: $0 % 9))  \($0 * 3)k" }.joined(separator: "\n")),
        ]
        let rows = VStack(alignment: .leading, spacing: 14) {
            ForEach(TimelineRender.entries(from: items)) { entry in
                TimelineRow(item: entry.item, result: entry.result, agent: "claude")
                Divider()
            }
        }
        .padding(16)

        let session = WireSession(id: UUID(), title: "Phone Commands", agent: "claude",
                                  activity: "idle", waitingFor: nil, subagentCount: 0,
                                  hasBackgroundWork: false, apiError: nil)
        let commands = SlashCommandCatalogFixture.commands
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = style == .light ? "light" : "dark"
            try write(image(of: rows, style: style, width: 393), "rows-\(name).png", to: directory)
            for draft in ["/re", "/", "/rescue"] {
                let model = SessionTimelineModel(sessionID: session.id, fleet: Fleet())
                model.draft = draft
                let composer = PromptComposer(session: session, model: model, commands: commands)
                let slug = draft == "/" ? "slash" : String(draft.dropFirst())
                try write(image(of: composer, style: style, width: 393), "composer-\(slug)-\(name).png", to: directory)
            }
        }
    }

    private func write(_ image: UIImage, _ file: String, to directory: URL) throws {
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent(file))
        print("RENDERED \(file) \(Int(image.size.width))x\(Int(image.size.height))")
    }

    private func image(of view: some View, style: UIUserInterfaceStyle, width: CGFloat) -> UIImage {
        let controller = UIHostingController(rootView: view.frame(width: width))
        controller.safeAreaRegions = []
        controller.overrideUserInterfaceStyle = style
        let fitted = controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let size = CGSize(width: width, height: ceil(fitted.height))
        controller.view.backgroundColor = .systemBackground
        controller.view.frame = CGRect(origin: .zero, size: size)
        let window = UIWindow(frame: controller.view.frame)
        window.rootViewController = controller
        window.overrideUserInterfaceStyle = style
        window.isHidden = false
        window.layoutIfNeeded()
        return UIGraphicsImageRenderer(size: size).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
    }
}

/// A list shaped like a real claude tab's: the built-ins and a few skills.
enum SlashCommandCatalogFixture {
    static let commands: [WireSlashCommand] = [
        .init(name: "compact", summary: "Summarize the conversation to free up context. Optional: what to keep"),
        .init(name: "clear", summary: "Start a new conversation in this tab"),
        .init(name: "rename", summary: "Rename this session"),
        .init(name: "model", summary: "Switch model, e.g. /model opus"),
        .init(name: "effort", summary: "Set reasoning effort: low, medium, high, xhigh, max"),
        .init(name: "context", summary: "Show what is using the context window"),
        .init(name: "reload-plugins", summary: "Reload plugins, skills, agents and hooks"),
        .init(name: "reload-skills", summary: "Reload skills"),
        .init(name: "closeout", summary: "Use when the user asks to wrap up, close out or finish a session — \"commit, merge, ship, clean up, close this session\"", source: WireSlashCommand.skill),
        .init(name: "codex:rescue", summary: "Delegate investigation, an explicit fix request, or follow-up rescue work to the Codex rescue subagent", source: WireSlashCommand.skill),
        .init(name: "superpowers:requesting-code-review", summary: "Use when completing tasks, implementing major features, or before merging", source: WireSlashCommand.skill),
        .init(name: "restoring-recordings", summary: "Use when improving or cleaning up a recording's audio or video", source: WireSlashCommand.skill),
    ]
}
