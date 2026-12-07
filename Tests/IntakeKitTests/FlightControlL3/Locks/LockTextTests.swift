import XCTest
@testable import IntakeKit

final class LockTextTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    func entry(_ path: String, task: String? = "t1") -> LockEntry {
        LockEntry(resource: path, mode: .exclusive,
                  holder: LockHolder(session: UUID(), agentName: "CopperDuck", task: task, lane: "main"),
                  since: t0, touchedAt: t0, sawDirty: false, byHand: false)
    }

    func testNoMessageNamesAWayAround() {
        let held = (0..<12).map { entry("f\($0).swift") }
        let all = [LockText.denied(held[0]), LockText.denied(entry("x", task: nil)), LockText.refusedCommit(held),
                   LockText.deadlock(held, with: "BlueLake"), LockText.unreachable]
        for text in all {
            let low = text.lowercased()
            for word in ["bypass", "no-verify", "override", "skip", "disable", "hookspath", "unset"] {
                XCTAssertFalse(low.contains(word), "\(word) in: \(text)")
            }
        }
    }

    func testDeniedNamesTheHolderTaskAndEveryWayForward() {
        XCTAssertEqual(LockText.denied(entry("Sources/a.swift")), """
        Flight Deck: Sources/a.swift is being edited by CopperDuck (task t1), who has not committed it yet.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        - Ask CopperDuck: flightdeck peer send "CopperDuck" "<your message>"
        - Wait for it: flightdeck lock wait "Sources/a.swift"
        """)
        XCTAssertTrue(LockText.denied(entry("a", task: nil)).hasPrefix("Flight Deck: a is being edited by CopperDuck, who has not"))
    }

    func testRefusedCommitListsAtMostTenThenTheRest() {
        let held = (0..<12).map { entry("f\($0).swift") }
        let lines = LockText.refusedCommit(held).components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Flight Deck refused this commit: f0.swift is being edited by CopperDuck (task t1).")
        XCTAssertEqual(lines.filter { $0.hasPrefix("f") || $0.contains("is being edited") }.count, 10)
        XCTAssertTrue(lines.contains("+2 more"))
        XCTAssertTrue(lines.contains("Commit only your own files: git commit -m \"…\" -- <your files>"))
        XCTAssertEqual(Array(lines.suffix(2)), Array(LockText.denied(held[0]).components(separatedBy: "\n").suffix(2)))
    }

    func testDeadlockAndUnreachable() {
        XCTAssertEqual(LockText.deadlock([entry("a"), entry("b")], with: "BlueLake"),
                       "Waiting would never end: BlueLake is waiting for a, b, which you hold. Commit those files first, then wait again.")
        XCTAssertEqual(LockText.unreachable, "Flight Deck is not answering, so it cannot check this commit. Commit again in a minute.")
    }
}
