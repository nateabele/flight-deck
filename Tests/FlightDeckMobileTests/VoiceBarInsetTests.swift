import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// The voice bar is stacked under the app's root, outside the navigation stack. Every list
/// inside the stack must scroll its last row clear of it. On a phone it did not: with voice mode on,
/// the Sessions list could not be scrolled to its last row (reported 2026-11-13). The bar then
/// sat in a root `safeAreaInset`, and a bottom inset outside a `NavigationStack` never reaches
/// the lists inside it. Neither does one applied after `.searchable`.
@MainActor
final class VoiceBarInsetTests: XCTestCase {
    private var window: UIWindow!

    override func tearDown() async throws {
        window = nil
        try await super.tearDown()
    }

    /// The app's shape: a searchable list as the stack's root, a pushed screen with its own
    /// bottom inset (as the timeline's composer), the bar over the root.
    private struct Root: View {
        let voice: VoiceSession
        let commander: VoiceCommander
        let fleet: FakeFleetPort
        @State var path: [Int]
        @State private var query = ""

        var body: some View {
            NavigationStack(path: $path) {
                List {
                    ForEach(0..<40, id: \.self) { Text("Row \($0)") }
                }
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic))
                .refreshable {}
                .navigationTitle("Sessions")
                .navigationDestination(for: Int.self) { _ in
                    List {
                        ForEach(0..<40, id: \.self) { Text("Item \($0)") }
                    }
                    .safeAreaInset(edge: .bottom) {
                        Text("Composer").frame(maxWidth: .infinity, minHeight: 44).background(.red)
                    }
                    .navigationTitle("Timeline")
                    }
            }
            .withVoiceBar(voice: voice, commander: commander, fleet: fleet)
            .environment(voice)
        }
    }

    func testSessionsListScrollsClearOfTheVoiceBar() async throws {
        let (host, barTop) = try await rendered(path: [])
        try assertLastRowClear(in: host, barTop: barTop)
    }

    func testPushedScreenScrollsClearOfTheVoiceBar() async throws {
        let (host, barTop) = try await rendered(path: [1])
        try assertLastRowClear(in: host, barTop: barTop)
    }

    func testNoRoomIsLeftWhileVoiceModeIsOff() async throws {
        let (host, _) = try await rendered(path: [], turnOn: false)
        let collection = try list(in: host)
        XCTAssertEqual(collection.adjustedContentInset.bottom, 0, "voice off leaves the list as it was")
    }

    // MARK: Helpers

    private func rendered(path: [Int], turnOn: Bool = true) async throws -> (UIViewController, CGFloat) {
        let fleet = FakeFleetPort()
        let seed = UUID()
        fleet.voiceSessions = [WireSession(id: seed, title: "Seed", agent: "claude", activity: "idle")]
        let settings = isolatedVoiceSettings()
        settings.followUpSeconds = 0
        let clock = ManualClock()
        let voice = VoiceSession(
            fleet: fleet, settings: settings, makeListener: { FakeListener() },
            speaker: FakeSpeaker(), audio: FakeVoiceAudio(), permissions: FakePermissions(),
            scheduler: clock.scheduler
        )
        let commander = VoiceCommander(fleet: fleet, session: voice, scheduler: clock.scheduler)

        func on() async {
            _ = await voice.turnOn()
            fleet.publish(fleet.voiceSessions)
            voice.focusedSession = seed
        }
        // On before the screen is drawn. Turned on after, the test window never draws the
        // bar's appearance (it does on a phone), so the layout could not be measured.
        if turnOn { await on() }
        let host = UIHostingController(rootView: Root(voice: voice, commander: commander, fleet: fleet, path: path))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.isHidden = false
        self.window = window
        settle()
        let barHeight = UIHostingController(rootView: VoiceBar(voice: voice, commander: commander, fleet: fleet))
            .sizeThatFits(in: CGSize(width: window.bounds.width, height: .infinity)).height
        XCTAssertEqual(barHeight > 40, turnOn, "the bar shows exactly while voice mode is on")
        return (host, window.bounds.height - window.safeAreaInsets.bottom - barHeight)
    }

    /// The topmost list: the pushed screen's when one is pushed.
    private func list(in host: UIViewController) throws -> UICollectionView {
        let all = descendants(of: host.view).compactMap { $0 as? UICollectionView }.filter { $0.window != nil }
        return try XCTUnwrap(all.last, "no list on screen")
    }

    private func assertLastRowClear(in host: UIViewController, barTop: CGFloat) throws {
        let collection = try list(in: host)
        let inset = collection.adjustedContentInset
        let maxY = collection.contentSize.height + inset.bottom - collection.bounds.height
        collection.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
        settle()
        let lastCell = try XCTUnwrap(collection.visibleCells.max { $0.frame.maxY < $1.frame.maxY })
        let lastBottom = lastCell.convert(lastCell.bounds, to: window).maxY
        XCTAssertLessThanOrEqual(lastBottom, barTop + 0.5,
                                 "the last row, scrolled as far as it goes, ends behind the voice bar")
    }

    private func settle() {
        window?.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        window?.layoutIfNeeded()
    }

    private func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }
}
