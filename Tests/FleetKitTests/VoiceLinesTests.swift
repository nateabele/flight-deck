import XCTest
@testable import FleetKit

final class VoiceLinesTests: XCTestCase {
    func testNeedsYou() {
        XCTAssertEqual(VoiceLines.needsYou(["Seed"]), "Seed needs you.")
        XCTAssertEqual(VoiceLines.needsYou(["Seed", "Auth"]), "Two sessions need you.")
        XCTAssertEqual(VoiceLines.needsYou(["one two three four five six"]), "one two three four needs you.")
    }

    func testFinished() {
        XCTAssertEqual(VoiceLines.finished(["Seed"]), "Seed finished.")
        XCTAssertEqual(VoiceLines.finished(["a", "b", "c"]), "Three sessions finished.")
    }

    func testStopped() {
        XCTAssertEqual(
            VoiceLines.stopped("Seed", label: "Stopped — API error 529 (overloaded) · retrying, attempt 2"),
            "Seed stopped: API error 529 (overloaded).")
        XCTAssertEqual(VoiceLines.stopped("Seed", label: "stopped — API error"), "Seed stopped: API error.")
    }

    func testPermission() {
        XCTAssertEqual(
            VoiceLines.permission("Seed", tool: "Bash", summary: "`git push origin master`"),
            "Seed wants to run Bash: git push origin master. Allow?")
        XCTAssertEqual(VoiceLines.permission("Seed", tool: "Bash", summary: nil), "Seed wants to run Bash. Allow?")
        XCTAssertEqual(VoiceLines.permission("Seed", tool: nil, summary: nil), "Seed asks permission. Allow?")
        XCTAssertEqual(
            VoiceLines.permission("Seed", tool: "Read", summary: "/Users/example/Projects/app/Sources/Main.swift"),
            "Seed wants to run Read: Sources/Main.swift. Allow?")
    }

    func testQuestion() {
        let q = PromptQuestion(header: "Language", question: "Which one?",
                               options: [.init(label: "Rust"), .init(label: "Go")])
        XCTAssertEqual(VoiceLines.question(q, offerOther: true),
                       "Language. Which one? One, Rust. Two, Go. Three, something else.")
        XCTAssertEqual(VoiceLines.question(q, offerOther: false), "Language. Which one? One, Rust. Two, Go.")
        var multi = q
        multi.multiSelect = true
        XCTAssertEqual(VoiceLines.question(multi, offerOther: false),
                       "Language. Which one? One, Rust. Two, Go. Say any that apply.")
    }

    func testPlanReady() {
        XCTAssertEqual(VoiceLines.planReady("Seed", planTitle: "Add voice mode"),
                       "Seed has a plan ready: Add voice mode. Approve, send back, or read it?")
        XCTAssertEqual(VoiceLines.planReady("Seed", planTitle: "a plan"),
                       "Seed has a plan ready. Approve, send back, or read it?")
    }

    func testStatus() {
        XCTAssertEqual(
            VoiceLines.status(waiting: ["Seed", "Auth"], stopped: 1, working: 5, droppedFinished: 0),
            "Two need you: Seed, Auth. One stopped. Five working.")
        XCTAssertEqual(
            VoiceLines.status(waiting: ["Seed"], stopped: 0, working: 0, droppedFinished: 4),
            "One needs you: Seed. And four more finished.")
        XCTAssertEqual(VoiceLines.status(waiting: [], stopped: 0, working: 0, droppedFinished: 0),
                       "Nothing needs you.")
    }

    func testFixedLines() {
        XCTAssertEqual(VoiceLines.sent, "Sent.")
        XCTAssertEqual(VoiceLines.denied, "Denied.")
        XCTAssertEqual(VoiceLines.sentBack, "Sent back.")
        XCTAssertEqual(VoiceLines.movedOn, "That question moved on")
        XCTAssertEqual(VoiceLines.lostMac, "Lost the Mac.")
        XCTAssertEqual(VoiceLines.notConnected, "Not connected.")
        XCTAssertEqual(VoiceLines.noSession, "No session in focus.")
        XCTAssertEqual(VoiceLines.useScreen, "Use the screen")
        XCTAssertEqual(VoiceLines.waitingNotWorking, "It's waiting on you, not working.")
    }

    func testReadback() {
        XCTAssertEqual(VoiceLines.readback("Approve the plan", title: "Seed"),
                       "Approve the plan for Seed. Say confirm.")
    }

    func testRetry() {
        XCTAssertEqual(VoiceLines.retry(optionCount: 3), "Say a number, one to three.")
        XCTAssertEqual(VoiceLines.retry(optionCount: 2), "Say a number, one or two.")
        XCTAssertEqual(VoiceLines.retry(optionCount: 1), "Say one.")
    }

    func testAnswered() {
        XCTAssertEqual(VoiceLines.answered(["Go"]), "Answered: Go.")
        XCTAssertEqual(VoiceLines.answered(["Rust", "`SQLite`."]), "Answered: Rust, SQLite.")
        XCTAssertEqual(VoiceLines.answered([]), "Answered.")
    }

    func testNeverDeliveredNamesTheSessionAndTheWords() {
        XCTAssertEqual(VoiceLines.neverDelivered("Seed", text: "run the tests"),
                       "Seed never got your message: run the tests.")
        let long = (1...20).map { "w\($0)" }.joined(separator: " ")
        XCTAssertEqual(VoiceLines.neverDelivered("Seed", text: long),
                       "Seed never got your message, starting: w1 w2 w3 w4 w5 w6 w7 w8.")
    }

    func testNeverDeliveredKeepsTheWholeAtTwelveWordsAndDoesNotDoubleTheStop() {
        let twelve = (1...12).map { "w\($0)" }.joined(separator: " ")
        XCTAssertEqual(VoiceLines.neverDelivered("Seed", text: twelve),
                       "Seed never got your message: \(twelve).")
        let thirteen = twelve + " w13"
        XCTAssertTrue(VoiceLines.neverDelivered("Seed", text: thirteen).contains(", starting: w1 w2"))
        XCTAssertEqual(VoiceLines.neverDelivered("Seed", text: "run the tests."),
                       "Seed never got your message: run the tests.")
    }
}
