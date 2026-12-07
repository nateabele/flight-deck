/// Whether the agent holding a task is really working on it, as its lease last read it.
public enum HolderHealth: Equatable, Sendable {
    case live
    /// The reason, in words for the person reading it.
    case stalled(String)
}
