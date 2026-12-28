@_exported import Darwin
import Foundation
import XCTest
@testable import FlightDeck

// What the app's tests ask of the app, answered with this package's stand-ins.

extension WatchClock {
    convenience init(appIsActive: @escaping () -> Bool) { self.init() }
    func fire() { beat() }
}

extension RoutingCapabilityRegistry {
    /// The tests hand in no adapter: they start tasks whose account is already leased.
    convenience init(_ none: [Never]) { self.init() }
}

/// Linux has no flag that stops the owner of a file from changing it, so the tests that need one are named in
/// Tests/fails-on-linux.txt.
let UF_IMMUTABLE: Int32 = 2
@discardableResult
func chflags(_ path: String, _ flags: UInt32) -> Int32 { errno = ENOTSUP; return -1 }

/// The hook that Flight Deck writes for br (`FlywheelSetup.beadsSyncHookContents`), whose file is the app's.
enum FlywheelSetup {
    static let beadsSyncHookContents = "#!/bin/sh\n[ -d .beads ] || exit 0\nbr sync --flush-only\ngit add -A .beads\n"
}

/// SwiftPM lists a class's tests for Linux as plain functions, and ends with a failed cast on a class of the main
/// actor that has no `async` test. Its generated list picks this one for those, which XCTest runs on the main thread.
func testCase<T: XCTestCase>(_ tests: [(String, (T) -> @MainActor () throws -> Void)]) -> XCTestCaseEntry {
    let plain: [(String, (T) -> () throws -> Void)] = tests.map { test in
        (test.0, { (instance: T) -> () throws -> Void in
            nonisolated(unsafe) let run = test.1(instance)
            return { try MainActor.assumeIsolated { try run() } }
        })
    }
    return testCase(plain)
}
