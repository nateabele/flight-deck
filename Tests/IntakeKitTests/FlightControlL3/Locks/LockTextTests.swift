import XCTest
@testable import IntakeKit

final class LockTextTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    func entry(_ path: String, task: String? = "t1", agent: String = "CopperDuck") -> LockEntry {
        LockEntry(resource: path, mode: .exclusive,
                  holder: LockHolder(session: UUID(), agentName: agent, task: task, lane: "main"),
                  since: t0, touchedAt: t0, sawDirty: false, byHand: false)
    }

    var landing: LandingHold { LandingHold(run: UUID(), branch: "fc/search-1a2b3c4d", paths: ["a.swift"], since: t0) }

    func testNoMessageNamesAWayAround() {
        let held = (0..<12).map { entry("f\($0).swift") }
        let all = [LockText.denied(held[0]), LockText.denied(entry("x", task: nil)), LockText.refusedCommit(held),
                   LockText.denied(held[0], isOpen: { _ in false }), LockText.refusedCommit(held, isOpen: { _ in false }),
                   LockText.deadlock(held, with: "BlueLake"), LockText.unreachable, LockText.landing(landing, path: "a.swift"),
                   LockText.deadlock(held, landing: landing), LockText.deadlock([byHand("a.swift"), held[0]], landing: landing)]
        for text in all {
            let low = text.lowercased()
            for word in ["bypass", "no-verify", "override", "skip", "disable", "hookspath", "unset"] {
                XCTAssertFalse(low.contains(word), "\(word) in: \(text)")
            }
        }
    }

    func testDeniedNamesTheHolderTaskAndEveryWayForward() {
        let e = entry("Sources/a.swift")
        XCTAssertEqual(LockText.denied(e), """
        Flight Deck: Sources/a.swift is being edited by CopperDuck (task t1), who has not committed it yet.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        - Ask CopperDuck: flightdeck peer send '\(e.holder.session.uuidString.lowercased())' '<your message>'
        - Wait for it: flightdeck lock wait ':/Sources/a.swift'
        """)
        XCTAssertTrue(LockText.denied(entry("a", task: nil)).hasPrefix("Flight Deck: a is being edited by CopperDuck, who has not"))
    }

    func testALandingNamesItsBranchAndEveryWayForward() throws {
        XCTAssertEqual(LockText.landing(landing, path: "Sources/a.swift"), """
        Flight Deck: Sources/a.swift is about to change on main: the branch fc/search-1a2b3c4d is landing.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        - Wait for it: flightdeck lock wait ":/Sources/a.swift"
        """)
        // The second has marks joined to its backticks, which a shell reads as backticks all the same.
        for odd in [#"it's $id `id` "x" \ $(id).swift"#, "a`\u{301}echo ran`\u{301}.swift"] {
            XCTAssertEqual(try arguments("Wait for it", in: LockText.landing(landing, path: odd)), ["lock", "wait", ":/" + odd])
        }
    }

    func byHand(_ resource: String) -> LockEntry {
        var e = entry(resource)
        e.byHand = true
        return e
    }

    func testACircleThroughALandingSaysHowToEndIt() throws {
        let start = "Waiting would never end: the branch fc/search-1a2b3c4d is waiting to land until "
        XCTAssertEqual(LockText.deadlock([entry("a.swift"), entry("b.swift")], landing: landing),
                       start + "a.swift, b.swift, which you hold, are committed. Commit those files first, then wait again.")
        XCTAssertEqual(LockText.deadlock([byHand("a.swift")], landing: landing),
                       start + #"a.swift, which you hold, are committed. Release those locks first (flightdeck lock release ":/a.swift"), then wait again."#)
        XCTAssertEqual(LockText.deadlock([entry("a.swift"), byHand("b.swift"), byHand("c.swift")], landing: landing),
                       start + "a.swift, b.swift, c.swift, which you hold, are committed. Commit those files first, then wait again. "
                           + #"Release those locks first (flightdeck lock release ":/b.swift" ":/c.swift"), then wait again."#)
    }

    /// `lock wait` takes a token without `byHand`, and no commit frees a token or a pattern.
    func testALockNoCommitFreesIsReleased() {
        let text = LockText.deadlock([entry("stack:db"), entry("Sources/**")], landing: landing)
        XCTAssertTrue(text.hasSuffix(#"are committed. Release those locks first (flightdeck lock release "stack:db" ":/Sources/**"), then wait again."#), text)
    }

    /// The same two ways out where no landing is involved.
    func testACircleOfAgentsSaysHowToEndIt() {
        let start = "Waiting would never end: BlueLake is waiting for "
        XCTAssertEqual(LockText.deadlock([byHand("a.swift")], with: "BlueLake"),
                       start + #"a.swift, which you hold. Release those locks first (flightdeck lock release ":/a.swift"), then wait again."#)
        XCTAssertEqual(LockText.deadlock([entry("a.swift"), entry("stack:db")], with: "BlueLake"),
                       start + "a.swift, stack:db, which you hold. Commit those files first, then wait again. "
                           + #"Release those locks first (flightdeck lock release "stack:db"), then wait again."#)
    }

    /// `:/` is the top of the reader's own checkout. A file in another one needs its whole path.
    func testAFileInAnotherCheckoutIsNamedInFull() throws {
        let top = "/tmp/it's a \"repo\" $id"
        let e = entry("a.swift"), hand = byHand("b.swift"), token = byHand("stack:db")
        XCTAssertEqual(try arguments("Wait for it", in: LockText.denied(e, top: top)), ["lock", "wait", top + "/a.swift"])
        XCTAssertEqual(try arguments("Wait for it", in: LockText.denied(token, top: top)), ["lock", "wait", "stack:db"])
        XCTAssertEqual(try arguments("Wait for it", in: LockText.refusedCommit([e], top: top)), ["lock", "wait", top + "/a.swift"])
        XCTAssertEqual(try arguments("Wait for it", in: LockText.landing(landing, path: "a.swift", top: top)), ["lock", "wait", top + "/a.swift"])
        let main = { (e: LockEntry) in e.resource == "c.swift" ? nil : "/main" }
        for text in [LockText.deadlock([e, hand, byHand("c.swift"), token], with: "BlueLake", top: main),
                     LockText.deadlock([e, hand, byHand("c.swift"), token], landing: landing, top: main)] {
            XCTAssertTrue(text.contains(" /main/a.swift, /main/b.swift, c.swift, stack:db, which you hold"), text)
            XCTAssertTrue(text.contains(#"(flightdeck lock release "/main/b.swift" ":/c.swift" "stack:db")"#), text)
        }
    }

    /// `lock wait` answers only an agent with a task, so nobody else is told to run it.
    func testACallerThatCannotWaitIsNotToldTo() {
        func without(_ text: String) -> String {
            text.components(separatedBy: "\n").filter { !$0.contains("lock wait") }.joined(separator: "\n")
        }
        let e = entry("a.swift"), closed = { (_: UUID) in false }
        XCTAssertEqual(LockText.denied(e, canWait: false), without(LockText.denied(e)))
        XCTAssertEqual(LockText.denied(e, canWait: false, isOpen: closed), without(LockText.denied(e, isOpen: closed)))
        XCTAssertEqual(LockText.refusedCommit([e], canWait: false), without(LockText.refusedCommit([e])))
        XCTAssertEqual(LockText.refusedCommit([e], canWait: false, isOpen: closed), without(LockText.refusedCommit([e], isOpen: closed)))
        XCTAssertEqual(LockText.landing(landing, path: "a.swift", canWait: false), """
        Flight Deck: a.swift is about to change on main: the branch fc/search-1a2b3c4d is landing.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        """)
    }

    /// What git left of a landing is named, and no way around it.
    func testACommitOfWhatALandingLeftIsRefusedInPlainWords() {
        XCTAssertEqual(LockText.halfLanding(["a.txt"]), "Flight Deck refused this commit: a.txt comes from a landing that stopped halfway in the main checkout, and nobody has tested it there.\nTake it out of the index first: git restore --staged -- a.txt\nCommit only your own files: git add <your new files>, then git commit -m '…' -- <your files>")
        let many = LockText.halfLanding((0..<12).map { "f\($0).txt" })
        XCTAssertTrue(many.contains("come from a landing") && many.contains("+2 more"), many)
    }

    func testRefusedCommitListsAtMostTenThenTheRest() {
        let held = (0..<12).map { entry("f\($0).swift") }
        let lines = LockText.refusedCommit(held).components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Flight Deck refused this commit: f0.swift is being edited by CopperDuck (task t1).")
        XCTAssertEqual(lines.filter { $0.hasPrefix("f") || $0.contains("is being edited") }.count, 10)
        XCTAssertTrue(lines.contains("+2 more"))
        XCTAssertTrue(lines.contains("Commit only your own files: git add <your new files>, then git commit -m '…' -- <your files>"))
        XCTAssertEqual(Array(lines.suffix(2)), Array(LockText.denied(held[0]).components(separatedBy: "\n").suffix(2)))
    }

    /// `peer send` finds only open tabs, so it is not offered for a closed one.
    func testAClosedHolderIsOnlyWaitedFor() {
        let open = entry("a.swift"), closed = entry("b.swift", agent: "GreenElk")
        let isOpen = { $0 == open.holder.session }
        XCTAssertEqual(LockText.denied(open, isOpen: isOpen), LockText.denied(open))
        XCTAssertEqual(LockText.denied(closed, isOpen: isOpen), """
        Flight Deck: b.swift is being edited by GreenElk (task t1), who has not committed it yet.
        Do one of these:
        - Commit your own finished work now, naming only your files.
        - Work in another file.
        - Wait for it: flightdeck lock wait ':/b.swift'
        """)
        XCTAssertEqual(LockText.refusedCommit([closed], isOpen: isOpen), """
        Flight Deck refused this commit: b.swift is being edited by GreenElk (task t1).
        Commit only your own files: git add <your new files>, then git commit -m '…' -- <your files>
        - Wait for it: flightdeck lock wait ':/b.swift'
        """)
        XCTAssertEqual(LockText.refusedCommit([open], isOpen: isOpen), LockText.refusedCommit([open]))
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
            let e = entry(name, agent: name), text = LockText.denied(e)
            XCTAssertEqual(try arguments("Wait for it", in: text), ["lock", "wait", ":/" + name])
            XCTAssertEqual(try arguments("Ask ", in: text), ["peer", "send", e.holder.session.uuidString.lowercased(), "<your message>"])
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
        XCTAssertEqual(try arguments("Ask ", in: text), ["peer", "send", e.holder.session.uuidString.lowercased(), "<your message>"])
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
