import XCTest
@testable import IntakeKit

/// The phone's live step list is the agent's own recorded actions in plain words: nothing is
/// invented, and a turn that has done nothing yet has no list.
final class ThreadStepsTests: XCTestCase {
    private func event(_ kind: ActivityKind, _ object: String?, verb: String?) -> ActivityEvent {
        ActivityEvent(kind: kind, object: object, at: Date(timeIntervalSince1970: 1_800_000_000), verb: verb)
    }

    private func activity(_ events: [ActivityEvent]?) -> SeatActivity {
        var a = SeatActivity(agent: .claude, startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        a.recent = events
        return a
    }

    func testNoActionsYetMeansNoSteps() {
        XCTAssertEqual(ThreadSteps.project(nil), [])
        XCTAssertEqual(ThreadSteps.project(activity(nil)), [])
        XCTAssertEqual(ThreadSteps.project(activity([event(.think, nil, verb: nil)])), [], "thinking is not a step")
    }

    func testEarlierActionsAreDoneInThePastTenseAndTheNewestIsLiveInThePresent() {
        let steps = ThreadSteps.project(activity([
            event(.read, "PLAN.md", verb: "Reading"),
            event(.think, nil, verb: nil),
            event(.search, "\"drawer\"", verb: "Searching"),
            event(.edit, "notes.md", verb: "Editing"),
        ]))
        XCTAssertEqual(steps, [ThreadStep(label: "Read PLAN.md", done: true),
                               ThreadStep(label: "Searched for “drawer”", done: true),
                               ThreadStep(label: "Editing notes.md", done: false)])
    }

    func testTheOtherVerbsHaveTheirOwnWords() {
        func label(_ verb: String, _ object: String?, past: Bool = true) -> String {
            ThreadSteps.words(event(.other, object, verb: verb), past: past)
        }
        XCTAssertEqual(label("Listing", nil), "Listed files")
        XCTAssertEqual(label("Listing", "Sources"), "Listed Sources")
        XCTAssertEqual(label("Running", "git log -8"), "Ran git log -8")
        XCTAssertEqual(label("Searching the web", "swiftui shimmer"), "Searched the web for “swiftui shimmer”")
        XCTAssertEqual(label("Fetching", "https://example.com", past: false), "Fetching https://example.com")
        XCTAssertEqual(label("Using", "TodoRead"), "Used TodoRead")
    }

    /// An event written before verbs were kept still reads, from its kind.
    func testAnEventWithoutAVerbFallsBackToItsKind() {
        XCTAssertEqual(ThreadSteps.words(event(.read, "PLAN.md", verb: nil), past: true), "Read PLAN.md")
        XCTAssertEqual(ThreadSteps.words(event(.run, "swift build", verb: nil), past: true), "Ran swift build")
    }

    func testARepeatIsOneLineAndTheListIsCapped() {
        let same = ThreadSteps.project(activity([event(.read, "a.md", verb: "Reading"), event(.read, "a.md", verb: "Reading"),
                                                 event(.read, "b.md", verb: "Reading")]))
        XCTAssertEqual(same.map(\.label), ["Read a.md", "Reading b.md"])

        let many = (0..<30).map { event(.read, "f\($0).md", verb: "Reading") }
        let steps = ThreadSteps.project(activity(many))
        XCTAssertEqual(steps.count, ThreadSteps.limit)
        XCTAssertEqual(steps.last, ThreadStep(label: "Reading f29.md", done: false))
        XCTAssertTrue(steps.dropLast().allSatisfy(\.done))
    }

    func testALongShellCommandIsCut() {
        let long = String(repeating: "x", count: 200)
        let label = ThreadSteps.words(event(.run, "rg " + long, verb: "Running"), past: true)
        XCTAssertLessThanOrEqual(label.count, "Ran ".count + ThreadSteps.objectLimit)
        XCTAssertTrue(label.hasSuffix("…"))
    }

    /// End to end through the parser that records them: a claude stream's tool calls become steps.
    func testTheParsersOwnEventsProjectToSteps() throws {
        var p = ActivityParser(agent: .claude, project: URL(fileURLWithPath: "/p/proj"), now: { Date(timeIntervalSince1970: 1_800_000_000) })
        func tool(_ name: String, _ input: [String: Any]) throws -> Data {
            var d = try JSONSerialization.data(withJSONObject: ["type": "assistant", "message": ["id": "m1", "content": [
                ["type": "tool_use", "name": name, "input": input]]]])
            d.append(0x0A)
            return d
        }
        p.feed(try tool("Read", ["file_path": "/p/proj/PLAN.md"]))
        p.feed(try tool("Grep", ["pattern": "drawer"]))
        XCTAssertEqual(ThreadSteps.project(p.activity), [ThreadStep(label: "Read PLAN.md", done: true),
                                                          ThreadStep(label: "Searching for “drawer”", done: false)])
    }
}
