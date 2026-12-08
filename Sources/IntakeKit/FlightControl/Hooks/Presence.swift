import Darwin
import Foundation

/// Whether something is there. `gone` is only for what is gone for sure: a disk that is not mounted, a
/// folder that may not be read, or a server that does not answer is `unknown`.
public enum Presence: Equatable, Sendable {
    case there, gone, unknown

    /// For at most 2 seconds: a server that is away can hold a file call up for good.
    static func of(_ path: String) -> Presence { inTime { look(path) } ?? .unknown }

    /// Where other disks and servers are mounted.
    private static let mounts = ["/", "/Volumes", "/Network", "/net", "/home", "/mnt"]

    private static func look(_ path: String) -> Presence {
        var st = stat()
        if stat(path, &st) == 0 { return .there }
        guard errno == ENOENT, path.hasPrefix("/") else { return .unknown }
        // The nearest folder above it that is there.
        var above = path
        while lstat(above, &st) != 0 {
            guard errno == ENOENT else { return .unknown }
            above = (above as NSString).deletingLastPathComponent
        }
        // A link to what is not there, or one that may be; or a place that a disk is mounted in, or on: an
        // empty folder may be that.
        guard stat(above, &st) == 0, !mounts.contains(above),
              let inside = try? FileManager.default.contentsOfDirectory(atPath: above), !inside.isEmpty else { return .unknown }
        return .gone
    }

    static func inTime<T: Sendable>(_ work: @escaping @Sendable () -> T) -> T? {
        let box = Box<T>(), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            box.value = work()
            done.signal()
        }
        return done.wait(timeout: .now() + 2) == .success ? box.value : nil
    }
    private final class Box<T>: @unchecked Sendable { var value: T? }
}
