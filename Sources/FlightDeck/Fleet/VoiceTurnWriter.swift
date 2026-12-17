import FleetKit
import Foundation

/// Writes the one-shot voice-turn marker the plugin's hook reads (`VoiceTurnMarkers`).
///
/// **A marker is written when the turn actually starts, never when the phone asks.** A spoken
/// prompt can sit in `SessionStore.promptQueue` for minutes: behind an open dialog, an unsent
/// multi-line draft, a pending rename, or a closed tab. (A busy agent does not hold it.) A
/// marker written at acceptance would sit on disk and condition whatever prompt the person
/// typed at the desk in the meantime. So `promptTyped` is called from the queue's `onSent`, the
/// moment the text lands in the pty, and `answered` when the dialog or plan is answered.
///
/// **And only for an agent that was idle when the typing started.** claude often attaches a
/// prompt typed mid-turn to the running turn without a `UserPromptSubmit`, and an interrupted
/// turn usually fires no `Stop`, so nothing would consume that marker but the next prompt typed
/// at the desk. `SessionStore.flushPromptQueue` makes that check; `VoiceTurnMarkers.promptLife`
/// is the hook's backstop.
///
/// Only the caller knows a turn is spoken, so every method here assumes `voice == true` and
/// the callers test the flag. The `Bool` result of `VoiceTurnMarkers.write` is dropped on
/// purpose: a marker that cannot be written costs the voice context for one turn, and must
/// never fail the prompt or the answer that is already on its way.
@MainActor
final class VoiceTurnWriter {
    /// A prompt older than this when it is typed is not a live conversation any more: the
    /// person spoke it, then went away and the queue held it. This keeps a long-queued prompt from being read aloud-style to a desk.
    static let freshness: TimeInterval = 60

    private let eventDirectory: URL
    private let now: () -> Date

    init(
        eventDirectory: URL = ClaudePluginLocation.eventDirectory,
        now: @escaping () -> Date = Date.init
    ) {
        self.eventDirectory = eventDirectory
        self.now = now
    }

    /// A spoken prompt was typed into `tab`, whose agent was idle. `enqueuedAt` is when the Mac first accepted it,
    /// kept across a restart requeue, so a retyped prompt does not get a fresh minute.
    func promptTyped(tab: UUID, token: UUID, enqueuedAt: Date) {
        let stamp = now()
        guard stamp.timeIntervalSince(enqueuedAt) <= Self.freshness else { return }
        VoiceTurnMarkers.write(
            VoiceTurnMarker(event: .userPromptSubmit, token: token, writtenAt: stamp),
            tab: tab, eventDirectory: eventDirectory)
    }

    /// A spoken allow, answer or plan approval succeeded for tool call `call`.
    func answered(tab: UUID, call: String, token: UUID) {
        VoiceTurnMarkers.write(
            VoiceTurnMarker(event: .postToolUse, toolUseID: call, token: token, writtenAt: now()),
            tab: tab, eventDirectory: eventDirectory)
    }

    /// Takes back the marker `token` wrote, after the answer it was written for failed. A
    /// marker carrying another token belongs to a different turn and is left alone, and so is
    /// a file that cannot be read: the hook's `Stop` rule still clears it.
    func withdraw(tab: UUID, token: UUID) {
        let file = VoiceTurnMarkers.url(tab: tab, eventDirectory: eventDirectory)
        guard let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let marker = try? decoder.decode(VoiceTurnMarker.self, from: data),
              marker.token == token else { return }
        try? FileManager.default.removeItem(at: file)
    }
}
