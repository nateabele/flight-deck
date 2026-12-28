import Foundation
import XCTest
@testable import FlightDeck

/// The stand-ins for libproc, which copy structs into the caller's memory.
final class ProcessTableTests: XCTestCase {
    /// In C these are always the same, and the shared callers offer room by either.
    func testAStructIsAsLongAsItsPlaceInAnArray() {
        XCTAssertEqual(MemoryLayout<kinfo_proc>.size, MemoryLayout<kinfo_proc>.stride)
        XCTAssertEqual(MemoryLayout<pipe_fdinfo>.size, MemoryLayout<pipe_fdinfo>.stride)
        XCTAssertEqual(MemoryLayout<proc_fdinfo>.size, MemoryLayout<proc_fdinfo>.stride)
        XCTAssertEqual(MemoryLayout<proc_vnodepathinfo>.size, MemoryLayout<proc_vnodepathinfo>.stride)
        XCTAssertEqual(MemoryLayout<proc_bsdinfo>.size, MemoryLayout<proc_bsdinfo>.stride)
        XCTAssertEqual(MemoryLayout<statfs>.size, MemoryLayout<statfs>.stride)
    }

    func testNothingIsWrittenPastTheRoomThatIsOffered() {
        let room = MemoryLayout<kinfo_proc>.size
        var bytes = [UInt8](repeating: 0xAA, count: room + 64)
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()], size = room
        XCTAssertEqual(bytes.withUnsafeMutableBytes { sysctl(&name, 4, $0.baseAddress, &size, nil, 0) }, 0)
        XCTAssertEqual(size, room)
        XCTAssertEqual(Array(bytes[room...]), [UInt8](repeating: 0xAA, count: 64))
        size = room - 1
        XCTAssertEqual(bytes.withUnsafeMutableBytes { sysctl(&name, 4, $0.baseAddress, &size, nil, 0) }, -1, "too little room")
    }
}
