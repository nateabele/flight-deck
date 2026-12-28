import Foundation

/// What the shared files use of Apple's `os`: `Logger`, written to stderr, and the lock.
///
/// Only what a person must see is written (`notice` and up); `FD_LOG=debug` writes everything. A server's
/// stdout is a command's JSON answer, so nothing here may go there.
public struct Logger: Sendable {
    private let label: String
    private static let level: Int = ProcessInfo.processInfo.environment["FD_LOG"] == "debug" ? 0 : 2

    public init(subsystem: String, category: String) { label = category }

    private func write(_ rank: Int, _ name: String, _ message: OSLogMessage) {
        guard rank >= Self.level else { return }
        FileHandle.standardError.write(Data("[\(label)] \(name): \(message.text)\n".utf8))
    }
    public func debug(_ message: OSLogMessage) { write(0, "debug", message) }
    public func info(_ message: OSLogMessage) { write(1, "info", message) }
    public func log(_ message: OSLogMessage) { write(2, "note", message) }
    public func notice(_ message: OSLogMessage) { write(2, "note", message) }
    public func warning(_ message: OSLogMessage) { write(3, "warning", message) }
    public func error(_ message: OSLogMessage) { write(4, "error", message) }
    public func fault(_ message: OSLogMessage) { write(5, "fault", message) }
}

public enum OSLogPrivacy: Sendable {
    case `public`, `private`, auto
    public enum Mask: Sendable { case hash, none }
    public static func `private`(mask: Mask) -> OSLogPrivacy { .private }
}

/// Apple's logger hides what is not marked `.public`, and so does this one: a server's log is read by
/// more people than its project is.
public struct OSLogMessage: ExpressibleByStringInterpolation, Sendable {
    let text: String
    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    public struct Interpolation: StringInterpolationProtocol, Sendable {
        var text = ""
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) { text += literal }
        /// Numbers are shown unmarked, as Apple's are.
        public mutating func appendInterpolation<T: BinaryInteger>(_ value: @autoclosure () -> T, privacy: OSLogPrivacy = .auto) { text += "\(value())" }
        public mutating func appendInterpolation<T>(_ value: @autoclosure () -> T, privacy: OSLogPrivacy = .auto) {
            if case .public = privacy { text += "\(value())" } else { text += "<private>" }
        }
    }
}

/// The lock, with Apple's rule that it owns what it guards.
public final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State
    public init(initialState: State) { state = initialState }
    public init(uncheckedState: State) { state = uncheckedState }
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&state)
    }
    public func withLockUnchecked<R>(_ body: (inout State) throws -> R) rethrows -> R { try withLock(body) }
}
public extension OSAllocatedUnfairLock where State == Void {
    convenience init() { self.init(initialState: ()) }
    func withLock<R>(_ body: () throws -> R) rethrows -> R { try withLock { (_: inout Void) in try body() } }
}
