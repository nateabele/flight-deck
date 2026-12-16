import FleetKit
import SwiftUI
import UIKit

/// The real conversation screen over a 2,000-message transcript served one page per round trip,
/// for `ScrollbackUITests`: what a fling to the top and a finger held there each do to paging is
/// a question only real touches can answer, because the rule turns on whether a finger is down.
///
/// The count of pages read backwards is drawn as `scrollback-pages`, so a test can wait on it.
struct ScrollbackHarness: View {
    @Observable final class Fleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
        static let rows = 2_000
        let session: UUID
        private(set) var olderPages = 0
        /// History waits for the first drag, or for Go, so a test can be at the top with nothing
        /// read yet. Otherwise the pages read on opening put the top thousands of points away.
        @ObservationIgnored private var isHolding = true
        @ObservationIgnored private var waiting: [() -> Void] = []
        func release() { isHolding = false; waiting.forEach { $0() }; waiting = [] }
        init(session: UUID) { self.session = session }

        func viewing(_ session: UUID?) {}
        func markRead(_ id: UUID) {}
        func timelinePage(_ request: FleetRequest,
                          then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void) {
            guard case .timeline(_, let anchor, let limit, _) = request else { return }
            var lower = Self.rows, upper = Self.rows
            switch anchor {
            case .latest: lower = Self.rows - limit
            case .before(let offset):
                olderPages += 1
                upper = offset / 10
                lower = max(0, upper - limit)
            default: break
            }
            let page = TimelinePage(
                session: session, items: (lower..<upper).map(Self.item), start: lower * 10, end: upper * 10,
                hasMore: lower > 0 && lower < upper, reset: false, source: "harness")
            let answer = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { completion(.success(page)) } }
            if isHolding, case .before = anchor { waiting.append(answer) } else { answer() }
        }
        func sendPrompt(_ command: FleetCommand,
                        then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func answerPrompt(_ command: FleetCommand,
                          then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}

        /// Rows of uneven height, so a position restored from an estimate shows up as a jump.
        static func item(_ row: Int) -> TimelineItem {
            TimelineItem(
                id: "\(row * 10)#0", kind: row % 5 == 0 ? .userTurn : .assistantText, status: .complete,
                body: .init(text: "Row \(row). " + String(repeating: "Some words of a reply. ", count: 1 + row % 9)))
        }
    }

    private static let id = UUID()
    @State private var fleet: Fleet
    @State private var model: SessionTimelineModel
    private let session = WireSession(id: id, title: "Harness", agent: "claude",
                                      activity: "idle", acceptsTypedAnswers: true)

    init() {
        let fleet = Fleet(session: Self.id)
        _fleet = State(initialValue: fleet)
        _model = State(initialValue: SessionTimelineModel(sessionID: Self.id, fleet: fleet))
    }

    /// Straight to the start of what is held, without the flings (and the pages they read) that
    /// getting there by hand takes.
    private static func scrollToTop() {
        func list(in view: UIView) -> UICollectionView? {
            view as? UICollectionView ?? view.subviews.lazy.compactMap(list).first
        }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let list = windows.lazy.compactMap(list).first else { return }
        list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false)
    }

    var body: some View {
        NavigationStack {
            SessionTimelineScreen(session: session, model: model, onAbortBlocked: { _ in })
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        HStack {
                            Text("\(fleet.olderPages)").accessibilityIdentifier("scrollback-pages")
                            Button("Go") { fleet.release() }
                            Button("Top") { Self.scrollToTop() }
                        }
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 1).onChanged { _ in fleet.release() })
        }
    }
}
