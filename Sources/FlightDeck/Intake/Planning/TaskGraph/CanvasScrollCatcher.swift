import AppKit
import SwiftUI

/// One wheel or two-finger scroll over the task graph, in the canvas's own points.
struct CanvasScroll {
    /// How far the picture should move, in screen points. AppKit has already applied the
    /// user's natural-scrolling setting, so the picture moves the way the fingers do.
    var delta: CGSize
    /// The pointer, top-left origin, as SwiftUI's gestures report it.
    var location: CGPoint
    /// ⌘ is held: zoom about `location` instead of panning.
    var zooms: Bool
}

/// Hands the task graph the scroll-wheel events over it (spec §6.1: scroll pans, ⌘-scroll zooms).
/// SwiftUI on macOS 14 has no scroll-wheel gesture for a `Canvas`.
///
/// A background view with a local monitor, not an overlay that overrides `scrollWheel(with:)`:
/// this view never takes part in hit testing, so clicks, drags, the context menu and the
/// canvas's accessibility children reach the canvas as they did before. An `NSView` in front of
/// SwiftUI content broke XCUITest hit-testing when measured (see `SidebarInputMonitor`).
///
/// An event over the canvas is used up; any other one carries on.
struct CanvasScrollCatcher: NSViewRepresentable {
    var onScroll: (CanvasScroll) -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView() }

    func updateNSView(_ view: CatcherView, context: Context) { view.onScroll = onScroll }

    static func dismantleNSView(_ view: CatcherView, coordinator: ()) { view.stop() }

    final class CatcherView: NSView {
        var onScroll: ((CanvasScroll) -> Void)?
        private var monitor: Any?

        /// A wheel's line delta, in points: about what a scroll view moves per line.
        private static let lineHeight: CGFloat = 10

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop() } else { start() }
        }

        private func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) ?? false } ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// Whether `event` was over this view, and so went to the canvas.
        private func handle(_ event: NSEvent) -> Bool {
            guard let onScroll, let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return false }
            let unit = event.hasPreciseScrollingDeltas ? 1 : Self.lineHeight
            onScroll(CanvasScroll(delta: CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit),
                                  location: point, zooms: event.modifierFlags.contains(.command)))
            return true
        }
    }
}
