import SwiftUI
import UIKit

/// Keeps the reader where they are when a page of history lands above them.
///
/// **A `List` does not do this by itself.** Rows inserted above the viewport leave its offset
/// alone, so the conversation jumps down by the page's height and the reader is suddenly forty
/// rows further back. That jump also carries the row that asks for the next page back on screen,
/// so each page that landed asked for another: one fling read a 2,000-message transcript to its
/// first line, with the list thrown about on every page (`ScrollbackUITests`).
///
/// **The one exception is a finger holding the list at its very top.** There the old behaviour is
/// the wanted one: pages keep streaming in under the finger for as long as it is held, which is
/// how a reader travels a long way back. Letting go ends it, because the next page that lands
/// goes above them and takes the row that asks for more off the screen with it.
///
/// Goes in the list's `.background`, and finds the list's `UICollectionView` from there. If a
/// future SwiftUI draws a `List` some other way, it finds nothing and does nothing.
struct ScrollbackAnchor: UIViewRepresentable {
    let model: SessionTimelineModel

    func makeUIView(context: Context) -> AnchorView { AnchorView(model: model) }
    func updateUIView(_ view: AnchorView, context: Context) { view.model = model }

    final class AnchorView: UIView {
        var model: SessionTimelineModel
        private weak var list: UICollectionView?
        private var observers: [NSKeyValueObservation] = []

        /// A row and where it sits on screen, kept current while nothing is being inserted.
        ///
        /// Counted from the END of the list: a page that lands above leaves that count alone, so
        /// it needs no map from message to row, which the status and notice rows above the
        /// conversation would otherwise have to be part of.
        private struct Place {
            var fromEnd: Int
            var screenY: CGFloat
            var isAtTop: Bool
        }
        private var place: Place?

        /// What the list held the last time its row count moved. Compared with the model only
        /// then: the model changes a moment before the list does, and a scroll tick in between
        /// would otherwise record the new `oldest` and hide the insertion that is about to come.
        private var shown: (count: Int, oldest: Int?, newestID: String?)?

        /// The row to put back, and where. Set when a page lands, spent in `layoutSubviews`.
        private var restoring: (item: Int, screenY: CGFloat)?

        init(model: SessionTimelineModel) {
            self.model = model
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // A pushed detail screen takes this out of the window. Whatever lands meanwhile moves
            // nothing the reader can see, so start afresh on the way back.
            observers = []
            list = nil
            place = nil
            shown = nil
            restoring = nil
            if window != nil { setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
            restore()
        }

        private func attach() {
            guard list == nil, window != nil else { return }
            var ancestor = superview
            while let view = ancestor, list == nil {
                list = Self.collectionView(in: view)
                ancestor = view.superview
            }
            guard let list else { return }
            observers = [
                list.observe(\.contentSize) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.listMoved() }
                },
                list.observe(\.contentOffset) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.listMoved() }
                },
            ]
        }

        private static func collectionView(in view: UIView) -> UICollectionView? {
            if let list = view as? UICollectionView { return list }
            for sub in view.subviews {
                if let found = collectionView(in: sub) { return found }
            }
            return nil
        }

        /// The list scrolled, or its rows changed. Either keeps the place current or, when a page
        /// of history is what changed, freezes it and asks for a layout pass to restore it in.
        private func listMoved() {
            guard restoring == nil, let list, list.numberOfSections > 0 else { return }
            let section = list.numberOfSections - 1
            let count = list.numberOfItems(inSection: section)
            let before = shown
            if before?.count != count {
                shown = (count, model.feed.oldest, model.rendered.last?.id)
            }
            if let before, before.count != count, let place,
               let was = before.oldest, let oldest = model.feed.oldest, oldest < was,
               !(list.isTracking && place.isAtTop) {
                let item = count - place.fromEnd - appended(since: before.newestID)
                if (0..<count).contains(item) {
                    restoring = (item, place.screenY)
                    // **Not here.** This runs inside the collection view's own batch update, and
                    // its next `layoutSubviews` puts back the offset it remembered from before
                    // (`_restoreOrAdjustContentOffsetIfNecessary`). An offset set now is
                    // overwritten, and one set again from that overwrite recurses. This view's
                    // own layout runs in the same commit, so the frame that shows the new rows
                    // already has them above the reader.
                    setNeedsLayout()
                    return
                }
            }
            capture(list, section: section, count: count)
        }

        /// How many rows arrived below the reader in the same update: a live turn can land
        /// together with a page of history.
        private func appended(since newestID: String?) -> Int {
            let rendered = model.rendered
            guard let newestID, let index = rendered.lastIndex(where: { $0.id == newestID })
            else { return 0 }
            return rendered.count - 1 - index
        }

        private func capture(_ list: UICollectionView, section: Int, count: Int) {
            let offset = list.contentOffset.y
            // The middle of the screen, because it is always a message: the top can be the
            // spinner, which stays first however many rows go in below it.
            let middle = CGPoint(x: list.bounds.midX, y: list.bounds.midY)
            guard let path = list.indexPathForItem(at: middle) ?? list.indexPathsForVisibleItems.max(),
                  path.section == section, let frame = list.layoutAttributesForItem(at: path)?.frame
            else { return place = nil }
            let firstVisible = list.indexPathForItem(
                at: CGPoint(x: list.bounds.midX, y: max(0, offset + list.adjustedContentInset.top)))
            place = Place(fromEnd: count - path.item, screenY: frame.minY - offset,
                          isAtTop: firstVisible.map { $0.section < section || $0.item == 0 } ?? false)
        }

        private func restore() {
            guard let restoring, let list else { return }
            // More than once, because the rows now on screen are measured for the first time at
            // their new position, and a height that differs from its estimate moves them again.
            for _ in 0..<4 {
                list.layoutIfNeeded()
                let section = list.numberOfSections - 1
                guard section >= 0, restoring.item < list.numberOfItems(inSection: section),
                      let frame = list.layoutAttributesForItem(
                        at: IndexPath(item: restoring.item, section: section))?.frame
                else { break }
                let offset = frame.minY - restoring.screenY
                guard abs(offset - list.contentOffset.y) > 0.5 else { break }
                if list.isTracking || list.isDecelerating {
                    // Assigned, which a drag or a fling carries on from.
                    list.contentOffset.y = offset
                } else {
                    // Set, which also ends an animated scroll. A tap on the status bar is one,
                    // aimed at a top that has just moved a page further away: left running, it
                    // drags the reader through every page that lands before it finishes.
                    list.setContentOffset(CGPoint(x: list.contentOffset.x, y: offset), animated: false)
                }
            }
            self.restoring = nil
            listMoved()
        }
    }
}
