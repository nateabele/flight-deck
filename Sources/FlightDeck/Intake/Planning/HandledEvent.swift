import AppKit

/// `NSApp.currentEvent` is the last event the app took from its queue, and AppKit keeps it until
/// it takes another. A callback that can arrive with no event of its own — VoiceOver's press on a
/// link, a focus change made by code or by VoiceOver — would read whatever came last (a click in
/// another window, a keystroke from minutes ago) as its cause. This reads it only when it can be
/// the cause: taken just now and, when a window is given, sent to that window.
enum HandledEvent {
    /// How long after its timestamp an event can still be the one being handled. Generous for a
    /// busy main thread; short beside any pause between two things a person does.
    static let maxAge: TimeInterval = 1

    /// `event` when it can be what is being handled now, else nil.
    static func current(_ event: NSEvent?, for window: NSWindow? = nil,
                        now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> NSEvent? {
        guard let event, abs(now - event.timestamp) <= maxAge else { return nil }
        if let window, event.windowNumber != window.windowNumber { return nil }
        return event
    }
}
