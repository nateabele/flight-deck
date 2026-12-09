import Foundation

/// Whether the agent holding a task is really working on it, from the signals the app has today.
public enum HolderHealth: Equatable, Sendable {
    case live
    /// The reason, in words for the person reading it.
    case stalled(String)

    /// No tab is stalled at once. An agent that is `working` (mid-turn, or with subagents or background
    /// work running) is live: `lastActive` moves only when a turn starts or ends, so a long turn has an
    /// old one. Otherwise an idle holder is stalled after `idleHolderAfter`, and one that is neither
    /// (at a dialog) after `silentHolderAfter`.
    public static func classify(tabExists: Bool, idle: Bool, working: Bool, lastActive: Date?, now: Date) -> HolderHealth {
        guard tabExists else { return .stalled("its tab is gone") }
        guard !working, let lastActive else { return .live }
        let quiet = now.timeIntervalSince(lastActive)
        if idle, quiet >= HonestStateTiming.idleHolderAfter { return .stalled("idle for 10 minutes holding a task") }
        if quiet >= HonestStateTiming.silentHolderAfter { return .stalled("silent for 30 minutes") }
        return .live
    }
}
