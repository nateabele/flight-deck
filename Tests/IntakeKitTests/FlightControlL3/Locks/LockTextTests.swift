import XCTest
@testable import IntakeKit

final class LockTextTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    func entry(_ path: String, task: String? = "t1", agent: String = "CopperDuck") -> LockEntry {
        LockEntry(resource: path, mode: .exclusive,
                  holder: LockHolder(session: UUID(), agentName: agent, task: task, lane: "main"),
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
        - Ask CopperDuck: flightdeck peer send 'CopperDuck' '<your message>'
        - Wait for it: flightdeck lock wait ':/Sources/a.swift'
        """)
        XCTAssertTrue(LockText.denied(entry("a", task: nil)).hasPrefix("Flight Deck: a is being edited by CopperDuck, who has not"))
    }

    func testRefusedCommitListsAtMostTenThenTheRest() {
        let held = (0..<12).map { entry("f\($0).swift") }
        let lines = LockText.refusedCommit(held).components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Flight Deck refused this commit: f0.swift is being edited by CopperDuck (task t1).")
        XCTAssertEqual(lines.filter { $0.hasPrefix("f") || $0.contains("is being edited") }.count, 10)
        XCTAssertTrue(lines.contains("+2 more"))
        XCTAssertTrue(lines.contains("Commit only your own files: git commit -m '…' -- <your files>"))
        XCTAssertEqual(Array(lines.suffix(2)), Array(LockText.denied(held[0]).components(separatedBy: "\n").suffix(2)))
    }

    /// What /bin/sh passes to `flightdeck` for the command after `label` in a message.
    private func arguments(_ label: String, in text: String) throws -> [String] {
        let line = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.contains(label) })
        let command = try XCTUnwrap(line.range(of: "flightdeck ").map { String(line[$0.lowerBound...]) })
        let sh = Process(), out = Pipe()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "id=EXPANDED; flightdeck() { printf '%s\\0' \"$@\"; }\n" + command]
        sh.standardOutput = out
        try sh.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        sh.waitUntilExit()
        XCTAssertEqual(sh.terminationStatus, 0, command)
        return data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
    }

    func testASuggestedCommandIsOneLiteralArgumentInAShell() throws {
        for name in ["app/$id.tsx", "a`echo ran`.swift", "a$(echo ran).swift", "it's \"quoted\".swift", "''", "a b;echo ran #.swift", "a\\.swift"] {
            let text = LockText.denied(entry(name, agent: name))
            XCTAssertEqual(try arguments("Wait for it", in: text), ["lock", "wait", ":/" + name])
            XCTAssertEqual(try arguments("Ask ", in: text), ["peer", "send", name, "<your message>"])
            XCTAssertEqual(try arguments("Wait for it", in: LockText.refusedCommit([entry(name)])), ["lock", "wait", ":/" + name])
        }
    }

    /// A path is from the top of the checkout, wherever the agent is. A token names no file.
    func testOnlyAPathIsFromTheTopOfTheCheckout() throws {
        XCTAssertEqual(try arguments("Wait for it", in: LockText.denied(entry("src/**"))), ["lock", "wait", ":/src/**"])
        XCTAssertEqual(try arguments("Wait for it", in: LockText.denied(entry("src/a:b.swift"))), ["lock", "wait", ":/src/a:b.swift"])
        XCTAssertEqual(try arguments("Wait for it", in: LockText.denied(entry("stack:db"))), ["lock", "wait", "stack:db"])
    }

    /// A control character is shown as `?`, which `lock wait` reads as "any one character": the
    /// command still waits for the file it means.
    func testControlCharactersAreNeverShown() throws {
        let e = entry("a\nb\u{1b}[31m\u{202e}c.swift", task: "t\n1", agent: "Copper\r\nDuck\u{2028}x")
        let plain = LockText.denied(entry("x"))
        let text = LockText.denied(e)
        XCTAssertEqual(text.components(separatedBy: "\n").count, plain.components(separatedBy: "\n").count)
        XCTAssertTrue(text.hasPrefix("Flight Deck: a?b?[31m?c.swift is being edited by Copper??Duck?x (task t?1), who"), text)
        XCTAssertEqual(try arguments("Wait for it", in: text), ["lock", "wait", ":/a?b?[31m?c.swift"])
        XCTAssertTrue(Glob.matches("a?b?[31m?c.swift", e.resource))
        XCTAssertEqual(try arguments("Ask ", in: text), ["peer", "send", e.holder.session.uuidString.lowercased(), "<your message>"],
                       "a name that cannot be shown is addressed by its tab")
        for other in [LockText.refusedCommit([e]), LockText.deadlock([e], with: e.holder.agentName)] {
            XCTAssertFalse(other.unicodeScalars.contains { $0 != "\n" && ($0.properties.generalCategory == .control
                || $0.properties.generalCategory == .format || $0.properties.generalCategory == .lineSeparator) }, other)
        }
        XCTAssertEqual(LockText.deadlock([e], with: e.holder.agentName).components(separatedBy: "\n").count, 1)
    }

    func testALongNameIsCutAtSixtyCharacters() throws {
        let e = entry("a.swift", agent: String(repeating: "n", count: 61))
        let text = LockText.denied(e)
        XCTAssertTrue(text.hasPrefix("Flight Deck: a.swift is being edited by \(String(repeating: "n", count: 59))… (task t1)"), text)
        XCTAssertEqual(try arguments("Ask ", in: text)[2], e.holder.session.uuidString.lowercased())
        let fits = String(repeating: "n", count: 60)
        XCTAssertTrue(LockText.denied(entry("a.swift", agent: fits)).contains("edited by \(fits) (task"))
        XCTAssertTrue(LockText.deadlock([e], with: e.holder.agentName).contains("\(String(repeating: "n", count: 59))… is waiting"))
    }

    func testDeadlockAndUnreachable() {
        XCTAssertEqual(LockText.deadlock([entry("a"), entry("b")], with: "BlueLake"),
                       "Waiting would never end: BlueLake is waiting for a, b, which you hold. Commit those files first, then wait again.")
        XCTAssertEqual(LockText.unreachable, "Flight Deck is not answering, so it cannot check this commit. Commit again in a minute.")
    }
}
