import AppKit
import SwiftUI

/// A file on the stage: a page, a Markdown text, or anything Quick Look draws. Over the plan or the product
/// until it is closed, by the person or by news that they have to see.
struct StageDocument: View {
    let document: GuideStage.Document
    let cursor: StageItem?
    let act: (StageItem) -> Void
    @StateObject private var find = DocumentFind()

    var body: some View {
        VStack(spacing: 0) {
            StageBar {
                StageBarButton("Back", symbol: "chevron.left", isOn: cursor == .closeDocument) { act(.closeDocument) }
                Spacer(minLength: 4)
                Text(document.url.lastPathComponent).stageFont(12.5, .semibold).foregroundStyle(.white)
                    .lineLimit(1).truncationMode(.middle).help(document.url.path)
                Spacer(minLength: 4)
                StageOpenOutside(url: document.url, isOn: cursor == .openOutside) { act(.openOutside) }
            }
            // Full width: the reader's margins are for a whole window, and would leave a panel a few words a line.
            BookmarkDocument(location: .init(url: document.url, isSavedCopy: false, scope: document.scope), margins: DocumentMargins(mode: .full), find: find)
                .id(document)
                .background(Color(nsColor: .textBackgroundColor))
                .accessibilityLabel(document.url.lastPathComponent)
        }
    }
}

/// "Open in Safari", "Open in BBEdit": whatever this Mac opens such a thing with. "Show in Finder" for a file
/// nothing opens.
struct StageOpenOutside: View {
    let url: URL, isOn: Bool
    let action: () -> Void
    @Environment(\.stageIsNarrow) private var isNarrow

    var body: some View {
        let words = DefaultBrowser.opener(for: url).map { "Open in \(DefaultBrowser.name(of: $0))" } ?? "Show in Finder"
        // Beside a long browser's name a narrow panel has no room for the product's.
        StageBarButton(isNarrow ? "Open" : words, symbol: "arrow.up.forward.app", isOn: isOn, action: action)
            .help(words)
            .accessibilityLabel(words)
            .accessibilityIdentifier("guide-stage-open-outside")
    }
}

/// The edge between the terminal and the stage, to drag. Inside the stage, since the terminal is a view of
/// AppKit's that takes every click over it.
struct StageEdgeHandle: View {
    /// The stage's width now, and what to make it. Nil is back to the usual.
    let width: CGFloat
    let resize: (CGFloat?) -> Void

    @State private var start: CGFloat?
    @State private var isHovered = false

    var body: some View {
        Color.clear
            .frame(width: 9)
            .contentShape(Rectangle())
            .overlay(alignment: .leading) {
                Capsule().fill(.white.opacity(start != nil ? 0.95 : isHovered ? 0.7 : 0.32)).frame(width: 4, height: 44)
                    // Seen on a white page too.
                    .background { Capsule().fill(.black.opacity(0.45)).padding(-1) }
                    .padding(.leading, 2.5)
            }
            .background { StageEdgeCursor() }
            .onHover { isHovered = $0 }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(StageSplit.space))
                .onChanged { drag in
                    let from = start ?? width
                    if start == nil { start = from }
                    resize(from - drag.translation.width)
                }
                .onEnded { _ in start = nil })
            .simultaneousGesture(TapGesture(count: 2).onEnded { resize(nil) })
            .help("Drag to make the panel wider or narrower. Double-click for the usual width.")
            .accessibilityElement()
            .accessibilityLabel("Width of the panel")
            .accessibilityValue("\(Int(width)) points")
            .accessibilityAdjustableAction { resize(width + ($0 == .increment ? 40 : -40)) }
            .accessibilityIdentifier("guide-stage-edge")
    }
}

private struct StageEdgeCursor: NSViewRepresentable {
    final class Area: NSView {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); window?.invalidateCursorRects(for: self) }
    }
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) {}
}
