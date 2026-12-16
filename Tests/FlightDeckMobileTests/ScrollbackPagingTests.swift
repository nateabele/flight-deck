import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// **A page of history lands above the reader, and the reader does not move.**
///
/// A `List` left alone keeps its offset when rows go in above it, so everything on screen jumped
/// a page further down, and the row that asks for the next page came back with it. See
/// `ScrollbackAnchor`. These mount the real screen in a real key window over a transcript served
/// one page per round trip, and read row positions off the collection view's layout. What a
/// finger changes is `ScrollbackUITests`'.
@MainActor
final class ScrollbackPagingTests: XCTestCase {
    /// A 2,000-message transcript on a Mac that answers each page after a round trip. Pages of
    /// history wait for `release()`, so a test can put the reader somewhere first.
    private final class Fleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
        static let rows = 2_000
        let session = UUID()
        private(set) var olderPages = 0
        private var waiting: [() -> Void]?

        init(holdsHistory: Bool) { waiting = holdsHistory ? [] : nil }

        func release() {
            let held = waiting ?? []
            waiting = nil
            held.forEach { $0() }
        }

        func viewing(_ session: UUID?) {}
        func markRead(_ id: UUID) {}
        func timelinePage(_ request: FleetRequest,
                          then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void) {
            guard case .timeline(_, let anchor, let limit, _) = request else { return }
            var lower = Self.rows, upper = Self.rows
            if case .latest = anchor { lower = Self.rows - limit }
            if case .before(let offset) = anchor {
                olderPages += 1
                upper = offset / 10
                lower = max(0, upper - limit)
            }
            let page = TimelinePage(
                session: session, items: (lower..<upper).map(Self.item), start: lower * 10, end: upper * 10,
                hasMore: lower > 0 && lower < upper, reset: false, source: "test")
            let answer = {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { completion(.success(page)) }
            }
            if case .before = anchor, waiting != nil { waiting?.append(answer) } else { answer() }
        }
        func sendPrompt(_ command: FleetCommand,
                        then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func answerPrompt(_ command: FleetCommand,
                          then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}

        /// Rows of uneven height: with even ones, a position restored from an estimate is right
        /// by luck.
        private static func item(_ row: Int) -> TimelineItem {
            TimelineItem(
                id: "\(row * 10)#0", kind: row % 5 == 0 ? .userTurn : .assistantText, status: .complete,
                body: .init(text: "Row \(row). "
                    + String(repeating: "Some words of a reply. ", count: 1 + row % 9)))
        }
    }

    private var window: UIWindow!
    private var cacheRoot: URL!

    override func tearDown() {
        window?.isHidden = true
        window = nil
        if let cacheRoot { try? FileManager.default.removeItem(at: cacheRoot) }
        super.tearDown()
    }

    private func mount(_ fleet: Fleet) throws -> (SessionTimelineModel, UICollectionView) {
        cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = SessionTimelineModel(sessionID: fleet.session, fleet: fleet,
                                         cache: PhoneCache(directory: cacheRoot))
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            SessionTimelineScreen(session: nil, model: model, onAbortBlocked: { _ in })
        })
        window.makeKeyAndVisible()
        spin(for: 2)
        return (model, try XCTUnwrap(collectionView(in: window), "the screen mounted no List"))
    }

    /// Where message `row` sits on screen, counted from the end of the list: what is above the
    /// messages (the spinner) comes and goes.
    private func screenY(of row: Int, in list: UICollectionView) throws -> CGFloat {
        // The bottom sentinel is the one row below the newest message.
        let item = list.numberOfItems(inSection: 0) - 1 - (Fleet.rows - row)
        let frame = try XCTUnwrap(list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))).frame
        return frame.minY - list.contentOffset.y
    }

    private func assertPagesLandAbove(aReaderAt start: CGFloat, line: UInt = #line) throws {
        let fleet = Fleet(holdsHistory: true)
        let (model, list) = try mount(fleet)
        XCTAssertEqual(model.feed.items.count, 40, "the premise: only the newest page is in", line: line)
        list.setContentOffset(CGPoint(x: 0, y: start - list.adjustedContentInset.top), animated: false)
        spin(for: 0.5)
        let middle = try XCTUnwrap(
            list.indexPathForItem(at: CGPoint(x: list.bounds.midX, y: list.bounds.midY)), line: line)
        let row = Fleet.rows - (list.numberOfItems(inSection: 0) - 1 - middle.item)
        let before = try screenY(of: row, in: list)

        fleet.release()
        spin(for: 3)

        XCTAssertGreaterThan(model.feed.items.count, 40, "no history landed, so nothing was tested", line: line)
        XCTAssertEqual(try screenY(of: row, in: list), before, accuracy: 1,
                       "history landing above moved what the reader was looking at", line: line)
        XCTAssertLessThanOrEqual(
            fleet.olderPages, SessionTimelineModel.prefetchPages,
            "a reader who is not touching the screen gets one run of pages, not one after another", line: line)
    }

    /// The report: at the very top the spinner stayed on screen however many pages went in below
    /// it, so it asked until the transcript ran out.
    func testHistoryLandsAboveAReaderRestingAtTheTop() throws {
        try assertPagesLandAbove(aReaderAt: 0)
    }

    func testHistoryLandsAboveAReaderWithTheSpinnerHalfOffScreen() throws {
        try assertPagesLandAbove(aReaderAt: 20)
    }

    /// The same defect with the top nowhere in sight, which is where a fling usually met it.
    func testHistoryLandsAboveAReaderPartWayDown() throws {
        try assertPagesLandAbove(aReaderAt: 900)
    }

    /// The opening scroll to the newest message and the first pages of history race each other.
    /// Each page that won pushed the newest message off the bottom of the screen.
    func testOpeningASessionStaysOnTheNewestMessageWhileHistoryLands() throws {
        let fleet = Fleet(holdsHistory: false)
        let (model, list) = try mount(fleet)
        spin(for: 2)

        XCTAssertGreaterThan(model.feed.items.count, 40, "no history landed, so nothing was tested")
        XCTAssertLessThan(try screenY(of: Fleet.rows - 1, in: list),
                          list.bounds.height - list.adjustedContentInset.bottom,
                          "the newest message is below the bottom of the screen")
    }

    private func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for sub in view.subviews {
            if let found = collectionView(in: sub) { return found }
        }
        return nil
    }

    private func spin(for seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
