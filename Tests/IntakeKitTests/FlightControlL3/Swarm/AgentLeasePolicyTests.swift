import XCTest
import IntakeKit

final class AgentLeasePolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func quiet(working: Bool = false, dialog: Bool = false, exempt: Bool = false,
                       tab: Bool = true, dead: Bool = false, at: Date? = nil) -> LeaseReading {
        LeaseReading(tabExists: tab, processDead: dead, working: working, atDialog: dialog,
                     exempt: exempt, transcriptAt: at)
    }

    /// A state whose transcript baseline is already set, so quiet readings are not growth.
    private func baselined() -> LeaseState {
        var s = LeaseState(task: "t-1")
        _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: 0)
        return s
    }

    func testTheSilentLadder() {
        var s = baselined()
        var nudges = 0
        var seconds = 0
        while seconds < 3_600 {
            seconds += 20
            let v = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: 20)
            if v == .nudge { nudges += 1 }
            switch seconds {
            case ..<900: XCTAssertEqual(v, .live, "at \(seconds)")
            case 900: XCTAssertEqual(v, .nudge)
            case 901..<1_800: XCTAssertEqual(v, .live, "at \(seconds)")
            case 1_800..<3_600: XCTAssertEqual(v, .stalled("silent for 30 minutes"), "at \(seconds)")
            default: XCTAssertEqual(v, .reclaim("silent for 60 minutes"))
            }
        }
        XCTAssertEqual(nudges, 1)
    }

    func testAWorkingAgentIsNeverReclaimed() {
        var s = baselined()
        var firstStalled: Int?
        for i in 1...1_800 { // 10 hours at 20 s
            let v = AgentLeasePolicy.step(&s, quiet(working: true, at: t0), elapsed: 20)
            switch v {
            case .live: break
            case .stalled(let why):
                if firstStalled == nil { firstStalled = i * 20 }
                XCTAssertEqual(why, "no output for 60 minutes, still running")
            default: XCTFail("working agent got \(v) at \(i * 20)")
            }
        }
        XCTAssertEqual(firstStalled, 3_600)
    }

    func testAnyOutputResetsEveryClock() {
        var s = baselined()
        for _ in 0..<179 { _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: 20) } // 3,580
        XCTAssertEqual(s.silent, 3_580)
        let v = AgentLeasePolicy.step(&s, quiet(at: t0.addingTimeInterval(5)), elapsed: 20)
        XCTAssertEqual(v, .live)
        XCTAssertEqual(s.silent, 0)
        XCTAssertEqual(s.noOutput, 0)
        XCTAssertEqual(s.gone, 0)
        XCTAssertFalse(s.nudged)
        // A dead process whose output keeps growing never reclaims.
        var d = baselined()
        for i in 1...600 {
            let v = AgentLeasePolicy.step(&d, quiet(dead: true, at: t0.addingTimeInterval(Double(i))), elapsed: 20)
            if case .reclaim = v { XCTFail("reclaimed a dead process that was still writing") }
        }
    }

    func testAnExemptAgentIsNeverReclaimed() {
        var s = baselined()
        for i in 1...1_800 {
            let v = AgentLeasePolicy.step(&s, quiet(exempt: true, at: t0), elapsed: 20)
            XCTAssertEqual(v, .live, "at \(i * 20)")
        }
        XCTAssertEqual(s.silent, 0)
        XCTAssertEqual(s.gone, 0)
    }

    func testAnAgentAtADialogIsNeverReclaimed() {
        var s = baselined()
        for i in 1...1_800 {
            let v = AgentLeasePolicy.step(&s, quiet(dialog: true, at: t0), elapsed: 20)
            if i * 20 < 1_800 { XCTAssertEqual(v, .live, "at \(i * 20)") }
            else { XCTAssertEqual(v, .stalled("waiting at a dialog for 30 minutes"), "at \(i * 20)") }
        }
    }

    func testGoneForTwoMinutes() {
        var s = baselined()
        for _ in 0..<5 { _ = AgentLeasePolicy.step(&s, quiet(tab: false, at: t0), elapsed: 20) } // 100
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(tab: false, at: t0), elapsed: 0), .stalled("its tab closed"))
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(tab: false, at: t0), elapsed: 20), .reclaim("its tab closed"))

        var p = baselined()
        for _ in 0..<5 { _ = AgentLeasePolicy.step(&p, quiet(dead: true, at: t0), elapsed: 20) }
        XCTAssertEqual(AgentLeasePolicy.step(&p, quiet(dead: true, at: t0), elapsed: 0), .stalled("its process ended"))
        XCTAssertEqual(AgentLeasePolicy.step(&p, quiet(dead: true, at: t0), elapsed: 20), .reclaim("its process ended"))

        var r = baselined()
        for _ in 0..<5 { _ = AgentLeasePolicy.step(&r, quiet(tab: false, at: t0), elapsed: 20) }
        _ = AgentLeasePolicy.step(&r, quiet(at: t0), elapsed: 20)
        XCTAssertEqual(r.gone, 0)
        XCTAssertEqual(AgentLeasePolicy.step(&r, quiet(tab: false, at: t0), elapsed: 20), .stalled("its tab closed"))
    }

    func testOneLongGapCountsAsOneStep() {
        var s = baselined()
        _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: 28_800)
        XCTAssertEqual(s.silent, 60)
        _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: -50)
        XCTAssertEqual(s.silent, 60)
    }

    func testAtMostThreeNudgesPerClaim() {
        var s = baselined()
        var nudges = 0
        for spell in 1...4 {
            for _ in 0..<50 { // 1,000 s of silence
                if AgentLeasePolicy.step(&s, quiet(at: s.transcriptAt), elapsed: 20) == .nudge { nudges += 1 }
            }
            _ = AgentLeasePolicy.step(&s, quiet(at: t0.addingTimeInterval(Double(spell))), elapsed: 20)
        }
        XCTAssertEqual(nudges, 3)
        XCTAssertEqual(s.nudges, 3)
    }

    func testTheFirstReadingWithADateIsGrowthAndARestoredDateIsNot() {
        var fresh = LeaseState(task: "t-2")
        fresh.silent = 500
        XCTAssertEqual(AgentLeasePolicy.step(&fresh, quiet(at: t0), elapsed: 20), .live)
        XCTAssertEqual(fresh.silent, 0)
        XCTAssertEqual(fresh.transcriptAt, t0)

        var restored = LeaseState(task: "t-2")
        restored.transcriptAt = t0
        restored.silent = 500
        _ = AgentLeasePolicy.step(&restored, quiet(at: t0), elapsed: 20)
        XCTAssertEqual(restored.silent, 520)

        // A nil reading after a known date is not growth.
        _ = AgentLeasePolicy.step(&restored, quiet(at: nil), elapsed: 20)
        XCTAssertEqual(restored.silent, 540)
        XCTAssertEqual(restored.transcriptAt, t0)
    }
}
