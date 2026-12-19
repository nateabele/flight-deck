import AppKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// Three branches each needed a Settings home and, built in parallel, each made a temporary one.
/// The joined build has exactly one: Flight Control, with five sections (Providers joined in P3).
/// A leftover top-level tab would show the same pane twice and leave one copy unmaintained.
@MainActor
final class FlightControlTabIntegrationTests: XCTestCase {
    func testOneTabFiveSections() {
        XCTAssertEqual(FlightControlSettingsTab.Section.allCases.map(\.identifier),
                       ["fc-section-routing", "fc-section-kinds", "fc-section-index", "fc-section-capacity", "fc-section-providers"])
        let raw = PreferencesTab.allCases.map { "\($0)" }
        XCTAssertTrue(raw.contains("flightControl"))
        XCTAssertFalse(raw.contains("capabilityIndex"))
        XCTAssertFalse(raw.contains("capacity"))
    }

    /// Parallel intakes have no section of their own: Set Up… on an intake names the project, and the first
    /// pane opens them.
    func testSetUpNamesTheProject() {
        let prefs = PreferencesStore(persistence: nil)
        XCTAssertNil(prefs.laneSettingsProject)
        PreferencesOpener.selectLaneSettings(prefs, project: "/tmp/a/../b/")
        XCTAssertEqual(prefs.laneSettingsProject, "/tmp/b")
        XCTAssertEqual(prefs.selectedTab, .flightControl)
    }

    func testFlightControlTabRendersEverySectionWithNoTools() throws {
        // The store has no capability index service here, so that section shows its fallback text.
        let prefs = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil)
        let routing = RoutingServiceSupport.make(prefs: prefs)
        for section in FlightControlSettingsTab.Section.allCases {
            let view = FlightControlSettingsTab(preferences: prefs, sessions: store, routing: routing,
                                                initialSection: section)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0, "\(section) drew nothing")
        }
    }
}
