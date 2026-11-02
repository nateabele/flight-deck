import AppKit
import SwiftUI

/// One wheel or two-finger scroll over the task graph, in the canvas's own points.
struct CanvasScroll {
    /// How far the picture should move, in screen points. AppKit has already applied the
    /// user's natural-scrolling setting, so the picture moves the way the fingers do.
    var delta: CGSize
    /// The pointer, top-left origin, as SwiftUI's gestures report it.
    var location: CGPoint
    /// The gesture began with ⌘ held: zoom about `location` instead of panning.
    var zooms: Bool
}

/// Who a scroll gesture belongs to. A trackpad gesture is decided once, when it begins, and keeps
/// that owner (and whether it zooms) through its last momentum event, so a page scroll that slides
/// under the pointer is never caught mid-gesture, and a pan that leaves the canvas keeps panning.
/// A mouse wheel's notch has no phases and is decided on its own.
struct CanvasScrollRoute: Equatable {
    enum Action: Equatable { case pass, pan, zoom }
    /// `lift`: the fingers left with no momentum yet (momentum may follow). `momentum`: an
    /// inertia event. `change`: a finger event mid-gesture.
    enum Step: Equatable { case begin, change, lift, momentum, end, single }

    private(set) var latched: Action?
    /// The latched gesture's fingers have lifted: a momentum event continues it, but a finger
    /// event means a new gesture whose `began` this view never saw (another monitor took it).
    private var lifted = false

    static func step(phase: NSEvent.Phase, momentum: NSEvent.Phase) -> Step {
        if phase.contains(.began) || phase.contains(.mayBegin) { return .begin }
        if momentum.contains(.ended) || momentum.contains(.cancelled) { return .end }
        if !momentum.isEmpty { return .momentum }
        if phase.contains(.ended) || phase.contains(.cancelled) { return .lift }
        return phase.isEmpty ? .single : .change
    }

    /// Over the canvas, ⌘ zooms. A plain scroll pans, except in a page that scrolls (the plan
    /// tabs in the intake document), where it is the page's.
    static func action(over: Bool, command: Bool, inPage: Bool) -> Action {
        guard over else { return .pass }
        if command { return .zoom }
        return inPage ? .pass : .pan
    }

    /// `over` is only read when a gesture begins, or for a wheel notch.
    mutating func route(_ step: Step, over: @autoclosure () -> Bool, command: Bool, inPage: Bool) -> Action {
        switch step {
        case .single:
            latched = nil
            lifted = false
            return Self.action(over: over(), command: command, inPage: inPage)
        case .begin:
            let action = Self.action(over: over(), command: command, inPage: inPage)
            latched = action
            lifted = false
            return action
        case .change:
            // A gesture that began before this view was watching is not taken mid-way, and
            // neither is one that began after the latched one lifted (its `began` went elsewhere).
            if lifted { latched = nil; lifted = false }
            return latched ?? .pass
        case .lift:
            lifted = true
            return latched ?? .pass
        case .momentum:
            lifted = false
            return latched ?? .pass
        case .end:
            defer { latched = nil; lifted = false }
            return latched ?? .pass
        }
    }
}

/// Hands the task graph the scroll-wheel events over it (spec §6.1: scroll pans, ⌘-scroll zooms).
/// SwiftUI on macOS 14 has no scroll-wheel gesture for a `Canvas`.
///
/// A background view with a local monitor, not an overlay that overrides `scrollWheel(with:)`:
/// this view never takes part in hit testing, so clicks, drags, the context menu and the
/// canvas's accessibility children reach the canvas as they did before. An `NSView` in front of
/// SwiftUI content broke XCUITest hit-testing when measured (see `SidebarInputMonitor`).
///
/// A scroll the canvas takes is used up; any other one carries on (see `CanvasScrollRoute`).
struct CanvasScrollCatcher: NSViewRepresentable {
    var onScroll: (CanvasScroll) -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView() }

    func updateNSView(_ view: CatcherView, context: Context) { view.onScroll = onScroll }

    static func dismantleNSView(_ view: CatcherView, coordinator: ()) { view.stop() }

    final class CatcherView: NSView {
        var onScroll: ((CanvasScroll) -> Void)?
        private var monitor: Any?
        private var route = CanvasScrollRoute()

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

        /// Inside a scrolling page, whose plain scrolls are the page's.
        var isInPage: Bool { enclosingScrollView != nil }

        /// Whether the canvas is what the pointer is over at `windowPoint`: in the part of it on
        /// screen (not clipped by an enclosing scroll view), and with nothing drawn over it there,
        /// such as the document's pinned bar. A view on top is what the window's hit test finds;
        /// SwiftUI content of the canvas's own host comes back as one of this view's ancestors.
        func owns(windowPoint: NSPoint) -> Bool {
            // `visibleRect` is not clipped to this view's own bounds when its SwiftUI host does not
            // clip (macOS 14's default): measured 400×300 for a 400×200 view.
            guard window != nil, !isHiddenOrHasHiddenAncestor,
                  visibleRect.intersection(bounds).contains(convert(windowPoint, from: nil)),
                  let content = window?.contentView,
                  let hit = content.hitTest(content.superview?.convert(windowPoint, from: nil) ?? windowPoint)
            else { return false }
            return isDescendant(of: hit) && (enclosingScrollView.map { hit.isDescendant(of: $0) } ?? true)
        }

        /// Whether `event` went to the canvas.
        private func handle(_ event: NSEvent) -> Bool {
            let action = route.route(CanvasScrollRoute.step(phase: event.phase, momentum: event.momentumPhase),
                                     over: event.window === window && owns(windowPoint: event.locationInWindow),
                                     command: event.modifierFlags.contains(.command), inPage: isInPage)
            guard action != .pass, let onScroll else { return false }
            let unit = event.hasPreciseScrollingDeltas ? 1 : Self.lineHeight
            onScroll(CanvasScroll(delta: CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit),
                                  location: convert(event.locationInWindow, from: nil), zooms: action == .zoom))
            return true
        }
    }
}
