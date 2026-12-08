import AppKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The drawer is under the terminal, in one stack: if it changes height the terminal is resized and
/// reflows. Locks change every few seconds, so nothing that follows them may.
@MainActor
final class ObserveDrawerHeightTests: XCTestCase {
    private typealias Wait = FlywheelProjection.Reservation

    private func agent(holds: [String] = [], waitsOn: [FlywheelProjection.Reservation] = []) -> FlywheelProjection.Agent {
        .init(name: "BlueLake", bead: nil, status: .active, holds: holds, waitsOn: waitsOn)
    }
    private func paths(_ count: Int) -> [String] { (0..<count).map { "f\($0).swift" } }
    private func row(_ lane: ObserveLane, _ agent: FlywheelProjection.Agent, _ assignment: SwarmAssignmentDetail? = nil) -> ObserveLaneRow {
        ObserveLaneModel.lanes(for: agent, assignment: assignment, unavailable: []).first { $0.lane == lane }!
    }

    func testTheFilesLaneNamesAFewFilesAndCountsTheRest() {
        let shown = [0: "no held or waited-on files", 1: "held ✓ f0.swift", 3: "held ✓ f0.swift, f1.swift, f2.swift",
                     4: "held ✓ f0.swift, f1.swift, f2.swift +1 more", 15: "held ✓ f0.swift, f1.swift, f2.swift +12 more",
                     200: "held ✓ f0.swift, f1.swift, f2.swift +197 more"]
        for (count, text) in shown { XCTAssertEqual(row(.files, agent(holds: paths(count))).detail, text) }
    }

    func testTheFilesLaneNamesOneFileItWaitsForAndCountsTheRest() {
        let waits = ["w0.swift", "w1.swift", "w2.swift"].map { Wait(file: $0, holder: "GreenFox", since: Date(), waiters: ["BlueLake"]) }
        XCTAssertEqual(row(.files, agent(waitsOn: [waits[0]])).detail, "waiting ◔ w0.swift · held by GreenFox · for 0m")
        XCTAssertEqual(row(.files, agent(holds: paths(15), waitsOn: waits)).detail,
                       "held ✓ f0.swift, f1.swift, f2.swift +12 more\nwaiting ◔ w0.swift · held by GreenFox · for 0m +2 more")
    }

    /// The age is the lock's: its holder may be hard at work.
    func testAWaitSaysHowLongTheFileHasBeenHeld() {
        let wait = Wait(file: "w.swift", holder: "GreenFox", since: Date(timeIntervalSinceNow: -45.5 * 60), waiters: ["BlueLake"])
        XCTAssertEqual(row(.files, agent(waitsOn: [wait])).detail, "waiting ◔ w.swift · held by GreenFox · for 45m")
    }

    func testTheWholeListIsThereOnHover() {
        for count in [0, 1, 15, 200] {
            let help = row(.files, agent(holds: paths(count))).help.components(separatedBy: "\n")
            XCTAssertEqual(help, count == 0 ? ["no held or waited-on files"] : paths(count).map { "held ✓ " + $0 })
        }
        let waits = ["w0.swift", "w1.swift"].map { Wait(file: $0, holder: "GreenFox", since: Date(), waiters: ["BlueLake"]) }
        let contest = ["waits on w0.swift, held by GreenFox · 0 min", "“refused”"]
        XCTAssertEqual(row(.files, agent(holds: ["f.swift"], waitsOn: waits), .init(lines: ["task t"], links: [], contest: contest)).help,
                       "held ✓ f.swift\nwaiting ◔ w0.swift · held by GreenFox · for 0m\nwaiting ◔ w1.swift · held by GreenFox · for 0m\n“refused”")
    }

    /// Laid out for real, in no window.
    private func height(_ agent: FlywheelProjection.Agent, _ assignment: SwarmAssignmentDetail?, width: CGFloat, collapsed: Bool) -> CGFloat {
        let drawer = ObserveDrawer(agent: agent, collapsed: collapsed, onToggleCollapse: {}, onJumpToRootCause: {}, onOpenDAG: {},
                                   assignment: assignment, usage: UsageService())
        return NSHostingView(rootView: drawer.frame(width: width)).fittingSize.height
    }

    func testNoLockOrWaitChangesTheDrawersHeight() {
        let long = "Sources/" + String(repeating: "deeply/nested/", count: 30) + "file.swift"
        let odd = "Sources/日本語/🧑‍🚀 نستعلیق བསྒྲུབས မြန်မာ.swift"
        let holds = [[], ["a.swift"], paths(15), paths(200), Array(repeating: long, count: 15), [odd, odd]]
        let waits: [[FlywheelProjection.Reservation]] = [[]] + [["a.swift", "GreenFox"], [long, String(repeating: "Long name ", count: 12)], [odd, "🦊 狐"]].map { text in
            (0..<3).map { _ in Wait(file: text[0], holder: text[1], since: Date(), waiters: ["BlueLake"]) }
        }
        let contests = [[], ["waits on \(long), held by GreenFox · 6 min", "“\(long) \(long)”"]]
        for width in [320, 500, 1_000] as [CGFloat] {
            for collapsed in [true, false] {
                let bare = height(agent(), .init(lines: ["task t"], links: []), width: width, collapsed: collapsed)
                XCTAssertGreaterThan(bare, 10)
                for hold in holds {
                    for wait in waits {
                        for contest in contests {
                            let now = height(agent(holds: hold, waitsOn: wait), .init(lines: ["task t"], links: [], contest: contest),
                                             width: width, collapsed: collapsed)
                            XCTAssertEqual(now, bare, accuracy: 0.01, "\(width) wide, \(hold.count) held, \(wait.first?.file.prefix(20) ?? "no") waits")
                        }
                    }
                }
            }
        }
    }
}
