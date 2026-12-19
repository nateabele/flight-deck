import Foundation

/// Local peer commands share the control socket's caller attribution and sandbox grant.
/// The sender is taken from its authenticated caller token, never a model-supplied name.
public struct WirePeerRequest: Codable, Equatable, Sendable {
    /// The error code of a send or ask that may have arrived: neither sent nor failed.
    public static let unknownOutcome = "peer_unknown"
    /// The same, when the same send again within two minutes cannot deliver it twice.
    public static let unknownOutcomeOnce = "peer_unknown_once"
    public var operation: String
    public var target: String?
    public var message: String?
    public var notifyWhenIdle: Bool
    public var after: Int
    public var source: UUID?
    /// `ask` only: seconds to hold the call open for the answer. Absent from older clients.
    public var timeout: Int?
    public init(operation: String, target: String? = nil, message: String? = nil,
                notifyWhenIdle: Bool = false, after: Int = 0, source: UUID? = nil, timeout: Int? = nil) {
        self.operation = operation; self.target = target; self.message = message
        self.notifyWhenIdle = notifyWhenIdle; self.after = after; self.source = source; self.timeout = timeout
    }
}
