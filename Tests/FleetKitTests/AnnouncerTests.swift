import XCTest
@testable import FleetKit

final class AnnouncerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    private func session(_ id: UUID = UUID(), activity: String? = "busy", call: OpenPromptIdentity = .unreported,
                         answerless: Bool = false, apiError: SessionAPIError? = nil,
                         subagents: Int = 0) -> WireSession {
        WireSession(id: id, title: "Seed", agent: "claude", activity: activity,
                    subagentCount: subagents, openPromptCall: call, apiError: apiError,
                    answerless: answerless)
    }

    private func with(_ s: WireSession, _ edit: (inout WireSession) -> Void) -> WireSession {
        var s = s
        edit(&s)
        return s
    }

    func testFirstSnapshotAfterConnectIsSilent() {
        var a = Announcer()
        let s = session(activity: "waiting", call: .call("x"))
        XCTAssertEqual(a.ingest(previous: nil, next: [s], voiceTurns: [], now: t0), [])
        XCTAssertEqual(a.flush(now: at(10)), [])
    }

    func testNewSessionInSnapshotIsBaseline() {
        var a = Announcer()
        let s = session(activity: "waiting", call: .call("x"))
        XCTAssertEqual(a.ingest(previous: [], next: [s], voiceTurns: [], now: t0), [])
        XCTAssertEqual(a.flush(now: at(10)), [])
    }

    func testWaitingWithPromptIsTierOne() {
        var a = Announcer()
        let busy = session(activity: "busy")
        let waiting = with(busy) { $0.activity = "waiting"; $0.openPromptCall = .call("c1") }
        XCTAssertEqual(a.ingest(previous: [busy], next: [waiting], voiceTurns: [], now: t0), [])
        XCTAssertEqual(a.flush(now: at(1)), [])
        let out = a.flush(now: at(2))
        XCTAssertEqual(out, [.needsYou([busy.id])])
        XCTAssertEqual(out.first?.tier, 1)
        XCTAssertEqual(out.first?.earcon, .needsYou)
    }

    func testAnswerlessWaitingIsSilent() {
        var a = Announcer()
        let busy = session(activity: "busy")
        let waiting = with(busy) { $0.activity = "waiting"; $0.answerless = true }
        _ = a.ingest(previous: [busy], next: [waiting], voiceTurns: [], now: t0)
        XCTAssertEqual(a.flush(now: at(5)), [])
    }

    func testSupersededPromptWhileWaitingReannounces() {
        var a = Announcer()
        let first = session(activity: "waiting", call: .call("c1"))
        let second = with(first) { $0.openPromptCall = .call("c2") }
        _ = a.ingest(previous: [first], next: [second], voiceTurns: [], now: t0)
        XCTAssertEqual(a.flush(now: at(2)), [.needsYou([first.id])])
        // The same dialog again is not new.
        _ = a.ingest(previous: [second], next: [second], voiceTurns: [], now: at(3))
        XCTAssertEqual(a.flush(now: at(9)), [])
    }

    func testApiErrorIsTierTwo() {
        var a = Announcer()
        let ok = session(activity: "idle")
        let err = with(ok) { $0.apiError = SessionAPIError(status: 529, kind: "overloaded") }
        let out = a.ingest(previous: [ok], next: [err], voiceTurns: [], now: t0)
        XCTAssertEqual(out, [.stopped(ok.id, label: "Stopped — API error 529 (overloaded)")])
        XCTAssertEqual(out.first?.tier, 2)
        XCTAssertEqual(out.first?.earcon, .failed)
        // A retry counter changing is not a new error.
        let retry = with(err) { $0.apiError?.retryAttempt = 2 }
        XCTAssertEqual(a.ingest(previous: [err], next: [retry], voiceTurns: [], now: at(1)), [])
    }

    func testVoiceTurnIdleIsVoiceReply() {
        var a = Announcer()
        let busy = session(activity: "busy")
        let idle = with(busy) { $0.activity = "idle" }
        let out = a.ingest(previous: [busy], next: [idle], voiceTurns: [busy.id], now: t0)
        XCTAssertEqual(out, [.voiceReply(busy.id)])
        XCTAssertEqual(out.first?.tier, 3)
        XCTAssertNil(out.first?.earcon)
        XCTAssertEqual(a.flush(now: at(5)), [])
    }

    func testOtherIdleIsFinished() {
        var a = Announcer()
        let busy = session(activity: "busy")
        let idle = with(busy) { $0.activity = "idle" }
        XCTAssertEqual(a.ingest(previous: [busy], next: [idle], voiceTurns: [], now: t0), [])
        let out = a.flush(now: at(2))
        XCTAssertEqual(out, [.finished([busy.id])])
        XCTAssertEqual(out.first?.tier, 4)
        XCTAssertEqual(out.first?.earcon, .done)
    }

    func testFinishedWithinTwoSecondsCoalesce() {
        var a = Announcer()
        let b1 = session(), b2 = session(), b3 = session()
        let prev = [b1, b2, b3]
        let i1 = with(b1) { $0.activity = "idle" }
        _ = a.ingest(previous: prev, next: [i1, b2, b3], voiceTurns: [], now: t0)
        _ = a.ingest(previous: [i1, b2, b3], next: [i1, with(b2) { $0.activity = "idle" }, b3], voiceTurns: [], now: at(1.5))
        XCTAssertEqual(a.flush(now: at(1.9)), [])
        XCTAssertEqual(a.flush(now: at(2.0)), [.finished([b1.id, b2.id])])
        XCTAssertEqual(a.flush(now: at(9)), [])
    }

    func testNeedsYouWithinTwoSecondsCoalesce() {
        var a = Announcer()
        let b1 = session(), b2 = session()
        let prev = [b1, b2]
        let w1 = with(b1) { $0.activity = "waiting" }
        let w2 = with(b2) { $0.activity = "waiting" }
        _ = a.ingest(previous: prev, next: [w1, b2], voiceTurns: [], now: t0)
        _ = a.ingest(previous: [w1, b2], next: [w1, w2], voiceTurns: [], now: at(1))
        XCTAssertEqual(a.flush(now: at(2)), [.needsYou([b1.id, b2.id])])
    }

    func testFloodCapDropsOnlyFinished() {
        var a = Announcer()
        // Six tier-2 announcements fill the window; they are never dropped.
        for i in 0..<6 {
            let ok = session(activity: "idle")
            let err = with(ok) { $0.apiError = SessionAPIError(status: 500) }
            XCTAssertEqual(a.ingest(previous: [ok], next: [err], voiceTurns: [], now: at(Double(i))).count, 1)
        }
        let busy = [session(), session(), session()]
        let idle = busy.map { b in with(b) { $0.activity = "idle" } }
        _ = a.ingest(previous: busy, next: idle, voiceTurns: [], now: at(10))
        XCTAssertEqual(a.flush(now: at(12)), [])
        XCTAssertEqual(a.droppedFinishedCount, 3)
        XCTAssertEqual(a.takeDropped(), 3)
        XCTAssertEqual(a.takeDropped(), 0)

        // A seventh tier-2 is still spoken over the cap.
        let ok = session(activity: "idle")
        let err = with(ok) { $0.apiError = SessionAPIError(status: 500) }
        XCTAssertEqual(a.ingest(previous: [ok], next: [err], voiceTurns: [], now: at(13)).count, 1)

        // The window rolls: a minute after the first, finished speaks again.
        _ = a.ingest(previous: busy, next: idle, voiceTurns: [], now: at(80))
        XCTAssertEqual(a.flush(now: at(82)).count, 1)
    }

    func testAnnounceFinishedOffSuppressesTierFour() {
        var a = Announcer(announceFinished: false)
        let busy = session()
        _ = a.ingest(previous: [busy], next: [with(busy) { $0.activity = "idle" }], voiceTurns: [], now: t0)
        XCTAssertEqual(a.flush(now: at(5)), [])
        XCTAssertEqual(a.droppedFinishedCount, 0)
    }

    func testProgressAndSubagentChangesAreSilent() {
        var a = Announcer()
        let s = session(activity: "busy")
        let changed = with(s) { $0.subagentCount = 3; $0.isUnread = true; $0.hasBackgroundWork = true; $0.title = "New" }
        XCTAssertEqual(a.ingest(previous: [s], next: [changed], voiceTurns: [], now: t0), [])
        XCTAssertEqual(a.flush(now: at(5)), [])
    }

    func testApiErrorSuppressesFinishedAndVoiceReply() {
        for voice in [false, true] {
            var a = Announcer()
            let busy = session(activity: "busy")
            let failed = with(busy) { $0.activity = "idle"; $0.apiError = SessionAPIError(status: 529, kind: "overloaded") }
            let out = a.ingest(previous: [busy], next: [failed], voiceTurns: voice ? [busy.id] : [], now: t0)
            XCTAssertEqual(out, [.stopped(busy.id, label: "Stopped — API error 529 (overloaded)")], "voice: \(voice)")
            XCTAssertEqual(a.flush(now: at(5)), [], "voice: \(voice)")
        }
    }

    func testNeedsYouWithdrawnWhenAnsweredInsideWindow() {
        var a = Announcer()
        let busy = session(activity: "busy")
        let waiting = with(busy) { $0.activity = "waiting"; $0.openPromptCall = .call("c1") }
        _ = a.ingest(previous: [busy], next: [waiting], voiceTurns: [], now: t0)
        _ = a.ingest(previous: [waiting], next: [with(waiting) { $0.activity = "busy"; $0.openPromptCall = .noPrompt }],
                     voiceTurns: [], now: at(1))
        XCTAssertEqual(a.flush(now: at(2)), [])
        XCTAssertEqual(a.flush(now: at(9)), [])
    }

    func testNeedsYouRequeuedWhenPromptChangesInsideWindow() {
        var a = Announcer()
        let busy = session(activity: "busy")
        let first = with(busy) { $0.activity = "waiting"; $0.openPromptCall = .call("c1") }
        let second = with(first) { $0.openPromptCall = .call("c2") }
        _ = a.ingest(previous: [busy], next: [first], voiceTurns: [], now: t0)
        _ = a.ingest(previous: [first], next: [second], voiceTurns: [], now: at(1))
        XCTAssertEqual(a.flush(now: at(2)), [])
        XCTAssertEqual(a.flush(now: at(3)), [.needsYou([busy.id])])
    }

    func testFinishedWithdrawnWhenBusyAgainInsideWindow() {
        var a = Announcer()
        let busy = session(activity: "busy")
        let idle = with(busy) { $0.activity = "idle" }
        _ = a.ingest(previous: [busy], next: [idle], voiceTurns: [], now: t0)
        _ = a.ingest(previous: [idle], next: [busy], voiceTurns: [], now: at(1))
        XCTAssertEqual(a.flush(now: at(2)), [])
        XCTAssertEqual(a.droppedFinishedCount, 0)
    }

    func testSessionWithoutAgentAndRemovedSessionAreSilent() {
        var a = Announcer()
        let dead = session(activity: nil)
        let waiting = session(activity: "busy")
        let w = with(waiting) { $0.activity = "waiting" }
        let deadErr = with(dead) { $0.apiError = SessionAPIError(status: 500) }
        XCTAssertEqual(a.ingest(previous: [dead, waiting], next: [deadErr], voiceTurns: [], now: t0), [])
        _ = w
        XCTAssertEqual(a.flush(now: at(5)), [])
    }
}
