import AppKit

/// Slides the rows of a SwiftUI `List` when a group in it opens or closes, the way an
/// `NSOutlineView` does for itself.
///
/// SwiftUI cannot be asked for this. Its `List` passes no animation to the table's row inserts and
/// removals, inside `withAnimation` or under `.animation(_:value:)` alike, so the rows jump
/// (measured on macOS 15.7 and 26.5; a plain `NSTableView` beside it slides). Adding the slide
/// option to those calls does nothing either, because SwiftUI makes them in an update batch that
/// drops it. So the change is applied at once and the motion is drawn afterwards: every row starts
/// where it was and moves to where it now is.
///
/// Only layers move. The store and the table are in their final state before the first frame, so a
/// click, a second toggle or a scroll during the slide acts on the real rows.
@MainActor
enum SidebarRowSlide {
    static let duration: TimeInterval = 0.25
    private static let key = "sidebar-row-slide"

    /// Runs `change`, which adds or removes rows directly below `header` and nowhere else, and
    /// slides the result. Anything else it turns out to have done is simply not animated.
    static func run(in table: NSTableView, header: Int, change: () -> Void) {
        guard let clip = table.enclosingScrollView?.contentView, let root = table.window?.contentView,
              header >= 0, header < table.numberOfRows else { return change() }

        let rowsBefore = table.numberOfRows
        let headerBefore = visualY(table.rect(ofRow: header).minY, of: table.rowView(atRow: header, makeIfNecessary: false), in: table)
        // Images, because a row that leaves gives its view back to the table at once.
        let before = visibleRows(of: table).filter { $0.index > header }.map { index, view in
            Before(index: index, size: view.frame.size, y: visualY(view.frame.minY, of: view, in: table), image: image(of: view))
        }
        finish(table)

        change()
        // Through every view hosting the table: on macOS 15 SwiftUI has not marked them for the
        // change yet, and laying out the root alone leaves the table with its old rows.
        var host: NSView? = table
        while let view = host { view.needsLayout = true; host = view.superview }
        root.layoutSubtreeIfNeeded()

        let added = table.numberOfRows - rowsBefore
        guard added != 0, header < table.numberOfRows else { return }
        let headerRect = table.rect(ofRow: header)
        // Non-zero only when closing shortened the list enough to scroll it.
        let headerOffset = headerBefore - onScreenY(headerRect.minY, in: table)
        let room = max(0, clip.bounds.maxY - headerRect.maxY)

        let after = Dictionary(uniqueKeysWithValues: visibleRows(of: table, make: true))
        var offsets: [CGFloat] = []
        // Rows the toggle removed, and rows it pushed out of view.
        var leaving: [Before] = []
        for row in before {
            if row.index + added > header, let view = after[row.index + added] {
                offsets.append(row.y - onScreenY(view.frame.minY, in: table))
            } else {
                leaving.append(row)
            }
        }
        // How far everything below the header travels. With no row below in view before and after
        // to measure it by, the group's own rows give it: only the ones in view, so a project of a
        // hundred tabs slides by one sidebar's height instead of streaking past.
        let headerBottom = onScreenY(headerRect.maxY, in: table)
        let distance: CGFloat
        if let measured = offsets.first {
            distance = measured
        } else if added > 0 {
            let arriving = after.filter { $0.key > header && $0.key <= header + added }.map(\.value.frame.maxY)
            distance = headerOffset - ((arriving.max() ?? headerRect.maxY) - headerRect.maxY)
        } else {
            let removed = leaving.filter { $0.index <= header - added }.map { $0.y + $0.size.height }
            distance = (removed.max() ?? headerBottom) - headerBottom
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let overlay = Overlay(frame: NSRect(x: 0, y: headerRect.maxY, width: table.bounds.width, height: room))
        CATransaction.setCompletionBlock { [weak table] in
            // Gone already when a newer slide took over, and the masks are then that slide's.
            guard let table, overlay.superview === table else { return }
            finish(table)
        }
        for (index, view) in after {
            // A row view made just now gets its layer at the next display, too late to slide: it
            // would appear in place with the rows below passing through it.
            if view.layer == nil { view.wantsLayer = true }
            if index <= header {
                slide(view.layer, from: headerOffset)
            } else {
                slide(view.layer, from: distance)
                if added > 0, index <= header + added { mask(view, below: headerRect.maxY, offset: distance) }
            }
        }
        table.addSubview(overlay)
        for row in leaving {
            let ghost = CALayer()
            ghost.contents = row.image
            ghost.contentsScale = table.window?.backingScaleFactor ?? 2
            ghost.anchorPoint = .zero
            ghost.bounds = CGRect(origin: .zero, size: row.size)
            // Where it ends up: as far from where it was as every other row moves.
            ghost.position = CGPoint(x: 0, y: row.y - headerBottom - distance)
            overlay.layer?.addSublayer(ghost)
            slide(ghost, from: distance)
        }
        CATransaction.commit()
    }

    private struct Before {
        let index: Int
        let size: CGSize
        let y: CGFloat
        let image: CGImage?
    }

    /// Holds the images of leaving rows, and clips them at the header they slide under.
    private final class Overlay: NSView {
        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private static func slide(_ layer: CALayer?, from offset: CGFloat) {
        guard let layer, offset != 0 else { return }
        let animation = CABasicAnimation(keyPath: "position.y")
        animation.fromValue = offset
        animation.toValue = 0
        // Additive, so a row whose measured height settles a frame later still lands in place.
        animation.isAdditive = true
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: key)
    }

    /// Keeps an arriving row from drawing over the header while it slides out from under it. The
    /// mask moves against the row, so its edge stays put.
    private static func mask(_ row: NSTableRowView, below edge: CGFloat, offset: CGFloat) {
        let mask = CALayer()
        mask.backgroundColor = .black
        mask.anchorPoint = .zero
        mask.bounds = CGRect(x: 0, y: 0, width: row.bounds.width, height: row.frame.maxY - edge + abs(offset))
        mask.position = CGPoint(x: 0, y: edge - row.frame.minY)
        row.layer?.mask = mask
        slide(mask, from: -offset)
    }

    private static func unmask(_ table: NSTableView) {
        table.enumerateAvailableRowViews { view, _ in view.layer?.mask = nil }
    }

    /// Ends whatever slide is showing, leaving the table as it really is.
    private static func finish(_ table: NSTableView) {
        table.subviews.filter { $0 is Overlay }.forEach { $0.removeFromSuperview() }
        table.enumerateAvailableRowViews { view, _ in view.layer?.removeAnimation(forKey: key) }
        unmask(table)
    }

    private static func visibleRows(of table: NSTableView, make: Bool = false) -> [(index: Int, view: NSTableRowView)] {
        let range = table.rows(in: table.visibleRect)
        guard range.length > 0 else { return [] }
        return (range.location..<(range.location + range.length)).compactMap { index in
            table.rowView(atRow: index, makeIfNecessary: make).map { (index, $0) }
        }
    }

    private static func onScreenY(_ y: CGFloat, in table: NSTableView) -> CGFloat {
        y - (table.enclosingScrollView?.contentView.bounds.minY ?? 0)
    }

    /// Where a row is drawn now, which is not its frame while an earlier slide is still running.
    private static func visualY(_ y: CGFloat, of view: NSTableRowView?, in table: NSTableView) -> CGFloat {
        var offset: CGFloat = 0
        if let layer = view?.layer, layer.animation(forKey: key) != nil, let shown = layer.presentation() {
            offset = shown.position.y - layer.position.y
        }
        return onScreenY(y, in: table) + offset
    }

    private static func image(of view: NSView) -> CGImage? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }
}
