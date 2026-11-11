import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Draws the voice bar in its four states (idle, listening, undo, readback) at phone width, in
/// light and dark, so it can be looked at.
///
/// **Not a test, and it asserts nothing**, as `CloudRenderHarness`: how a bar sits is a picture.
/// Skipped unless `FD_RENDER_VOICE_BAR` is set (pass it to `xcodebuild` as
/// `TEST_RUNNER_FD_RENDER_VOICE_BAR=1`). A path in it is the output directory; any other value
/// writes to `defaultDirectory`. Each state comes from a real `VoiceSession` and
/// `VoiceCommander` over the voice fakes, so the picture is of the state the tests check.
@MainActor
final class VoiceBarRenderHarness: XCTestCase {
    private static let defaultDirectory =
        "/tmp/voice-bar"

    private var directory: URL? {
        guard let value = ProcessInfo.processInfo.environment["FD_RENDER_VOICE_BAR"], !value.isEmpty else { return nil }
        return URL(fileURLWithPath: value.hasPrefix("/") ? value : Self.defaultDirectory, isDirectory: true)
    }

    private let seed = UUID()

    func testDrawVoiceBar() async throws {
        try XCTSkipUnless(directory != nil, "set FD_RENDER_VOICE_BAR to draw the voice bar")
        let directory = self.directory!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fleet = FakeFleetPort()
        fleet.voiceSessions = [WireSession(id: seed, title: "flight-deck seed cache", agent: "claude", activity: "busy")]
        var listeners: [FakeListener] = []
        let settings = isolatedVoiceSettings()
        settings.followUpSeconds = 0
        let clock = ManualClock()
        let speaker = FakeSpeaker()
        let voice = VoiceSession(
            fleet: fleet, settings: settings,
            makeListener: { let l = FakeListener(); listeners.append(l); return l },
            speaker: speaker, audio: FakeVoiceAudio(), permissions: FakePermissions(),
            scheduler: clock.scheduler
        )
        _ = await voice.turnOn()
        fleet.publish(fleet.voiceSessions)
        let commander = VoiceCommander(fleet: fleet, session: voice, scheduler: clock.scheduler)
        voice.focusedSession = seed
        func state() -> VoiceBarState { VoiceBarState(session: voice, commander: commander, sessions: fleet.voiceSessions) }

        var states: [(String, VoiceBarState)] = [("idle", state())]
        voice.tap()
        listeners.last?.say("add a test for the cache eviction")
        states.append(("listening", state()))
        clock.advance(VoiceSession.endpointSilence)
        states.append(("undo", state()))
        commander.undo()
        commander.handle("interrupt")
        states.append(("readback", state()))

        for (name, state) in states {
            for scheme in [ColorScheme.light, .dark] {
                let file = "\(name)\(scheme == .dark ? "-dark" : "").png"
                let image = try XCTUnwrap(render(state, scheme: scheme))
                try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent(file))
                print("RENDERED \(directory.appendingPathComponent(file).path)")
            }
        }
    }

    /// The bar at the foot of a screen-width strip, over a stand-in for the content it sits under.
    private func render(_ state: VoiceBarState, scheme: ColorScheme) -> UIImage? {
        let view = VStack(spacing: 0) {
            Color(uiColor: .systemGroupedBackground).frame(height: 40)
            VoiceBarContent(state: state)
        }
        .frame(width: 390)
        .environment(\.colorScheme, scheme)
        .background(Color(uiColor: .systemBackground))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        return renderer.uiImage
    }
}
