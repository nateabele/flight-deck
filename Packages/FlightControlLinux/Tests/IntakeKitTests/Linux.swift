@_exported import Darwin
import Foundation
import XCTest

// What the shared tests take from macOS's Foundation and XCTest.

func getrusage(_ who: __rusage_who, _ usage: inout rusage) { _ = getrusage(__rusage_who_t(who.rawValue), &usage) }

/// Only prints a time on macOS too: no test asserts on it.
struct XCTClockMetric {}
extension XCTestCase { func measure(metrics: [XCTClockMetric], _ body: () -> Void) { body() } }

/// The one part of that file which other tests use: the memory that is this process's alone.
enum AgentLoginProxyTests {
    static func footprint() -> Int {
        let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
        let line = status.split(separator: "\n").first { $0.hasPrefix("RssAnon:") } ?? ""
        return (line.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int($0) } ?? 0) * 1024
    }
}
