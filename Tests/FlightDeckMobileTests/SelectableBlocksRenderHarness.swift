import FleetKit
import MarkdownUI
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Draws every kind of timeline block as the conversation now draws it — each one a text view a
/// long press selects inside — beside the MarkdownUI rendering the markdown blocks used to have,
/// so the two can be compared by eye. **Not a test; it asserts nothing**, as
/// `CommandRenderHarness`. Skipped unless an empty `.render` file exists in
/// `DerivedData/selectable-renders-ios`.
@MainActor
final class SelectableBlocksRenderHarness: XCTestCase {
    private var directory: URL? {
        let marked = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("DerivedData/selectable-renders-ios", isDirectory: true)
        return FileManager.default.fileExists(atPath: marked.appendingPathComponent(".render").path) ? marked : nil
    }

    private static func say(_ n: Int, _ text: String) -> TimelineItem {
        TimelineItem(id: "\(n)#0", kind: .assistantText, status: .complete, body: .init(text: text),
                     at: "2026-12-14T10:00:\(String(format: "%02d", n))Z")
    }

    static let markdown = """
    ## What changed

    Every block is selectable now, with **bold**, `inline code` and a [link](https://example.com).

    ```swift
    struct Example {
        let name = "fence"   // a comment
        func run() -> Int { 42 }
    }
    ```

    - First item, long enough to wrap onto a second line so the hanging indent shows.
    - Second item
      - Nested item
    1. Ordered one
    2. Ordered two

    > A quote, which also wraps onto a second line when it is long enough to need one.

    | Column | Value | Notes |
    |---|---:|---|
    | alpha | 42 | the **first** row |
    | beta | 7 | `code` in a cell |
    """

    static let items: [TimelineItem] = [
        TimelineItem(id: "1#0", kind: .userTurn, status: .complete,
                     body: .init(text: "Which blocks can I select in?"), at: "2026-12-14T10:00:01Z"),
        say(2, markdown),
        TimelineItem(id: "3#0", kind: .thinking, status: .complete,
                     body: .init(text: "Thinking about which rows draw machine text and which draw markdown."),
                     at: "2026-12-14T10:00:03Z"),
        TimelineItem(id: "4#0", kind: .toolCall, status: .complete,
                     body: .init(text: "{\"command\":\"ls -la\"}", summary: "ls -la Sources", tool: "Bash",
                                 callID: "toolu_1"), at: "2026-12-14T10:00:04Z"),
        TimelineItem(id: "5#0", kind: .toolResult, status: .complete,
                     body: .init(text: (1...9).map { "line \($0) of output https://example.com/\($0)" }.joined(separator: "\n"),
                                 tool: "Bash", callID: "toolu_1"), at: "2026-12-14T10:00:05Z"),
        TimelineItem(id: "6#0", kind: .systemNotice, status: .complete,
                     body: .init(text: "/rename Selectable Harness", tool: "command-name"),
                     at: "2026-12-14T10:00:06Z"),
        TimelineItem(id: "7#0", kind: .systemNotice, status: .complete,
                     body: .init(text: "Session renamed to: Selectable Harness", tool: "local-command-stdout"),
                     at: "2026-12-14T10:00:07Z"),
    ]

    func testDrawSelectableBlocks() throws {
        try XCTSkipUnless(directory != nil, "touch DerivedData/selectable-renders-ios/.render to draw")
        let directory = self.directory!
        let rows = VStack(alignment: .leading, spacing: 14) {
            ForEach(TimelineRender.entries(from: Self.items)) { entry in
                TimelineRow(item: entry.item, result: entry.result, agent: "claude", onReply: { _ in })
                Divider()
            }
        }
        .padding(16)
        let before = Markdown(Self.markdown)
            .markdownTheme(TimelineMarkdown.theme)
            .font(.body)
            .padding(16)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = style == .light ? "light" : "dark"
            try write(image(of: rows, style: style, width: 393), "after-rows-\(name).png", to: directory)
            try write(image(of: before, style: style, width: 393), "before-markdown-\(name).png", to: directory)
        }
    }

    private func write(_ image: UIImage, _ file: String, to directory: URL) throws {
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent(file))
        print("RENDERED \(file) \(Int(image.size.width))x\(Int(image.size.height))")
    }

    private func image(of view: some View, style: UIUserInterfaceStyle, width: CGFloat) -> UIImage {
        let controller = UIHostingController(rootView: view.frame(width: width).markdownCodeSyntaxHighlighter(.claudeCode))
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
