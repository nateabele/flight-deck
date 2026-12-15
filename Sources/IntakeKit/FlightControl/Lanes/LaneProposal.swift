import Foundation

/// What Flight Deck proposes for a project's lane settings.
public enum LaneProposal {
    /// A path git ignores in the main checkout, and how much it holds.
    public struct Ignored: Equatable, Sendable {
        /// Relative to the checkout, with no trailing slash.
        public var path: String
        public var bytes: Int64
        public init(path: String, bytes: Int64) { self.path = path; self.bytes = bytes }
    }
}
