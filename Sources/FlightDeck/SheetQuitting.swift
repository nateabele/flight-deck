import AppKit
import SwiftUI

extension View {
    /// Lets the app quit while this sheet is up, or only while `allowed`.
    ///
    /// AppKit refuses to quit under any sheet: ⌘Q does nothing and an Apple event times out. That is right for
    /// a sheet that would lose something, and wrong for one that comes up by itself or may stay for hours.
    func quittable(_ allowed: Bool = true) -> some View {
        background { SheetQuitting(allowed: allowed).accessibilityHidden(true) }
    }
}

/// SwiftUI has no word for it, so this reaches the window the sheet is in.
private struct SheetQuitting: NSViewRepresentable {
    let allowed: Bool

    func makeNSView(context: Context) -> Reach { Reach() }
    func updateNSView(_ view: Reach, context: Context) { view.allowed = allowed }

    final class Reach: NSView {
        var allowed = true { didSet { apply() } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }
        private func apply() { window?.preventsApplicationTerminationWhenModal = !allowed }
    }
}
