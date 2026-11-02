import XCTest
import AppKit
@testable import FlightDeck

/// XCTAssert autoclosures cannot await; evaluate first, then assert.
func expect(_ ok: Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(ok, message(), file: file, line: line) }
func expectNot(_ ok: Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(ok, message(), file: file, line: line) }

