import XCTest
@testable import FleetKit

/// A clock that moves only when the test moves it, so every limit is tested without waiting.
private final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [(id: UUID, deadline: Instant, wake: CheckedContinuation<Void, Error>)] = []

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    var sleeping: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, Error>) in
                let now: Result<Void, Error>? = lock.withLock {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline <= current { return .success(()) }
                    sleepers.append((id, deadline, wake))
                    return nil
                }
                if let now { wake.resume(with: now) }
            }
        } onCancel: {
            let wake = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: i).wake
            }
            wake?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            current = current.advanced(by: duration)
            let due = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return due.map(\.wake)
        }
        due.forEach { $0.resume() }
    }

    func waitForSleepers(_ n: Int) async {
        while sleeping < n { await Task.yield() }
    }
}

/// Each call takes the next scripted reply. `.hang` waits until cancelled; `.held` waits until
/// the test releases it with a reply.
private final class ScriptedInvestigator: @unchecked Sendable {
    enum Reply { case json(String), hang, held, fail }
    private let lock = NSLock()
    private var script: [Reply]
    private var _inputs: [String] = []
    private var release: CheckedContinuation<String, Never>?
    var inputs: [String] { lock.withLock { _inputs } }

    init(_ script: [Reply]) { self.script = script }

    func waitForCalls(_ n: Int) async {
        while inputs.count < n { await Task.yield() }
    }

    func releaseHeld(with json: String) {
        let r = lock.withLock { () -> CheckedContinuation<String, Never>? in defer { release = nil }; return release }
        r?.resume(returning: json)
    }

    var model: @Sendable (String) async throws -> Data {
        { [self] input in
            let next: Reply = lock.withLock {
                _inputs.append(input)
                return script.isEmpty ? .json("not scripted") : script.removeFirst()
            }
            switch next {
            case .json(let json): return Data(json.utf8)
            case .hang:
                try await Task.sleep(nanoseconds: 600_000_000_000)
                throw CancellationError()
            case .fail:
                throw URLError(.cannotConnectToHost)
            case .held:
                let json = await withCheckedContinuation { c in lock.withLock { release = c } }
                return Data(json.utf8)
            }
        }
    }
}

private final class FakeLookups: TowerLookupPort, @unchecked Sendable {
    private let lock = NSLock()
    private var _runs: [TowerLookup] = []
    var runs: [TowerLookup] { lock.withLock { _runs } }
    let answer: (TowerLookup) -> String
    init(_ answer: @escaping (TowerLookup) -> String = { _ in "nothing here" }) { self.answer = answer }
    func run(_ lookup: TowerLookup) async -> String {
        lock.withLock { _runs.append(lookup) }
        return answer(lookup)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
}

final class TowerInvestigationTests: XCTestCase {
    private let search = #"{"kind":"search","session":"s1","words":"tests failed"}"#
    private let read = #"{"kind":"read","session":"s1","at":120,"count":10}"#

    private func investigation(_ model: ScriptedInvestigator, _ lookups: FakeLookups,
                               clock: ManualClock = ManualClock()) -> TowerInvestigation {
        TowerInvestigation(model: model.model, lookups: lookups, clock: clock)
    }

    // MARK: the loop

    func testLooksUpThenAnswers() async {
        let model = ScriptedInvestigator([.json(search), .json(#"{"kind":"answer","text":"Two tests failed at 10:02."}"#)])
        let lookups = FakeLookups { _ in "at 120 [10:02] output (error): 2 tests failed" }
        let answer = await investigation(model, lookups).run(question: "did the tests pass?", sessions: ["s1"], onSlow: {})
        XCTAssertEqual(answer, "Two tests failed at 10:02.")
        XCTAssertEqual(lookups.runs, [.search(session: "s1", words: "tests failed")])
        XCTAssertEqual(model.inputs.count, 2)
        XCTAssertTrue(model.inputs[0].contains("did the tests pass?"), model.inputs[0])
        XCTAssertTrue(model.inputs[0].contains("\"lookupsLeft\":6"), model.inputs[0])
        XCTAssertTrue(model.inputs[1].contains("2 tests failed"), model.inputs[1])
        XCTAssertTrue(model.inputs[1].contains("\"lookupsLeft\":5"), model.inputs[1])
    }

    func testStopsAtSixLookupsAndSaysWhatItFound() async {
        let model = ScriptedInvestigator(Array(repeating: .json(read), count: 6)
            + [.json(#"{"kind":"answer","text":"It ran the tests twice; I couldn't tell if the last run passed."}"#)])
        let lookups = FakeLookups()
        let answer = await investigation(model, lookups).run(question: "did they pass?", sessions: ["s1"], onSlow: {})
        XCTAssertEqual(lookups.runs.count, 6)
        XCTAssertEqual(model.inputs.count, 7)
        XCTAssertTrue(model.inputs[6].contains("No more lookups"), model.inputs[6])
        XCTAssertTrue(model.inputs[6].contains("\"lookupsLeft\":0"), model.inputs[6])
        XCTAssertEqual(answer, "It ran the tests twice; I couldn't tell if the last run passed.")
    }

    func testAtTheLimitALookIsNotAnAnswer() async {
        let model = ScriptedInvestigator(Array(repeating: .json(read), count: 7))
        let lookups = FakeLookups()
        let answer = await investigation(model, lookups).run(question: "q", sessions: ["s1"], onSlow: {})
        XCTAssertEqual(lookups.runs.count, 6, "the closing call allows no seventh lookup")
        XCTAssertEqual(answer, TowerInvestigation.couldNotSettle)
    }

    /// The ledger's T6 minor: a model that cannot be reached is not "couldn't settle that from
    /// the transcript. Ask the agent.", which blames the transcript and sends the person away.
    func testAModelThatCannotBeReachedSaysSo() async {
        let model = ScriptedInvestigator([.fail, .fail])
        let lookups = FakeLookups()
        let answer = await investigation(model, lookups).run(question: "q", sessions: ["s1"], onSlow: {})
        XCTAssertEqual(answer, TowerInvestigation.modelUnreachable)
        XCTAssertTrue(lookups.runs.isEmpty)
    }

    func testStopsAtTwentySeconds() async {
        let clock = ManualClock()
        let model = ScriptedInvestigator([.json(search), .hang,
                                          .json(#"{"kind":"answer","text":"Found one failure so far."}"#)])
        let lookups = FakeLookups()
        let inv = investigation(model, lookups, clock: clock)
        let running = Task { await inv.run(question: "q", sessions: ["s1"], onSlow: {}) }
        await model.waitForCalls(2)
        await clock.waitForSleepers(2)   // the "Checking." timer and the twenty-second one
        clock.advance(by: .seconds(19))
        XCTAssertEqual(model.inputs.count, 2, "nothing moves before the limit")
        clock.advance(by: .seconds(1))
        let answer = await running.value
        XCTAssertEqual(answer, "Found one failure so far.")
        XCTAssertEqual(lookups.runs.count, 1)
        XCTAssertEqual(model.inputs.count, 3)
        XCTAssertTrue(model.inputs[2].contains("No more lookups"), model.inputs[2])
        XCTAssertTrue(model.inputs[2].contains("nothing here"), "the closing call keeps what was found")
    }

    func testAClosingCallThatHangsGivesTheFixedLine() async {
        let clock = ManualClock()
        let model = ScriptedInvestigator([.hang, .hang])
        let inv = investigation(model, FakeLookups(), clock: clock)
        let running = Task { await inv.run(question: "q", sessions: ["s1"], onSlow: {}) }
        await model.waitForCalls(1)
        await clock.waitForSleepers(2)
        clock.advance(by: .seconds(20))
        await model.waitForCalls(2)
        await clock.waitForSleepers(1)
        clock.advance(by: TowerInvestigation.closingLimit)
        let answer = await running.value
        XCTAssertEqual(answer, TowerInvestigation.couldNotSettle)
    }

    func testSaysCheckingAfterTwoSeconds() async {
        let clock = ManualClock()
        let model = ScriptedInvestigator([.held])
        let slow = Counter()
        let inv = investigation(model, FakeLookups(), clock: clock)
        let running = Task { await inv.run(question: "q", sessions: ["s1"], onSlow: { slow.bump() }) }
        await model.waitForCalls(1)
        await clock.waitForSleepers(2)
        clock.advance(by: .milliseconds(1_999))
        XCTAssertEqual(slow.count, 0)
        clock.advance(by: .milliseconds(1))
        while slow.count == 0 { await Task.yield() }
        clock.advance(by: .seconds(5))
        model.releaseHeld(with: #"{"kind":"answer","text":"Done."}"#)
        let answer = await running.value
        XCTAssertEqual(answer, "Done.")
        XCTAssertEqual(slow.count, 1, "Checking. is said once")
    }

    func testAQuickAnswerSaysNoChecking() async {
        let slow = Counter()
        let model = ScriptedInvestigator([.json(#"{"kind":"answer","text":"Yes."}"#)])
        _ = await investigation(model, FakeLookups()).run(question: "q", sessions: ["s1"], onSlow: { slow.bump() })
        XCTAssertEqual(slow.count, 0)
    }

    func testAnswerFormatHasNoActions() async {
        let close = #"{"kind":"close","session":"s1"}"#
        XCTAssertThrowsError(try TowerInvestigationStep.decode(Data(close.utf8)))
        XCTAssertThrowsError(try TowerInvestigationStep.decode(Data(#"{"kind":"prompt","session":"s1","text":"x"}"#.utf8)))
        for kind in ["prompt", "allow", "deny", "close", "open", "interrupt", "approvePlan"] {
            XCTAssertFalse(TowerInvestigation.jsonSchema.contains("\"\(kind)\""), kind)
        }
        let model = ScriptedInvestigator([.json(close), .json(close)])
        let lookups = FakeLookups()
        let answer = await investigation(model, lookups).run(question: "q", sessions: ["s1"], onSlow: {})
        XCTAssertTrue(lookups.runs.isEmpty, "nothing acts")
        XCTAssertEqual(answer, TowerInvestigation.couldNotSettle)
    }

    func testDecodesEachLookup() throws {
        func step(_ json: String) throws -> TowerInvestigationStep { try TowerInvestigationStep.decode(Data(json.utf8)) }
        XCTAssertEqual(try step(search), .look(.search(session: "s1", words: "tests failed")))
        XCTAssertEqual(try step(read), .look(.read(session: "s1", at: 120, count: 10)))
        XCTAssertEqual(try step(#"{"kind":"read","session":"s1"}"#), .look(.read(session: "s1", at: nil, count: 20)))
        XCTAssertEqual(try step(#"{"kind":"events","session":"s2","before":99}"#), .look(.events(session: "s2", before: 99)))
        XCTAssertEqual(try step(#"{"kind":"answer","text":" Yes. "}"#), .answer("Yes."))
        XCTAssertThrowsError(try step(#"{"kind":"answer","text":"  "}"#))
        XCTAssertThrowsError(try step(#"{"kind":"search","session":"s1","words":""}"#))
    }

    func testStopEndsTheLoopWithoutAClosingCall() async {
        let model = ScriptedInvestigator([.hang, .json(#"{"kind":"answer","text":"late"}"#)])
        let inv = investigation(model, FakeLookups())
        let running = Task { await inv.run(question: "q", sessions: ["s1"], onSlow: {}) }
        await model.waitForCalls(1)
        running.cancel()
        let answer = await running.value
        XCTAssertEqual(answer, TowerInvestigation.stopped)
        XCTAssertEqual(model.inputs.count, 1, "a stop is not a limit: no closing call")
    }

    func testEarlierFindingsReachTheFirstCall() async {
        let model = ScriptedInvestigator([.json(search), .json(#"{"kind":"answer","text":"Two failed."}"#),
                                          .json(#"{"kind":"answer","text":"The parser one."}"#)])
        let inv = investigation(model, FakeLookups { _ in "FAILED testParser, FAILED testLexer" })
        let first = await inv.investigate(question: "did the tests pass?", sessions: ["s1"], earlier: nil, onSlow: {})
        XCTAssertEqual(first.answer, "Two failed.")
        XCTAssertTrue(first.notes.contains("FAILED testParser"), first.notes)
        _ = await inv.investigate(question: "which one first?", sessions: ["s1"], earlier: first.notes, onSlow: {})
        XCTAssertTrue(model.inputs[2].contains("FAILED testParser"), model.inputs[2])
        XCTAssertTrue(model.inputs[2].contains("which one first?"), model.inputs[2])
    }

    func testEachResultIsCappedBeforeTheModelSeesIt() async {
        let model = ScriptedInvestigator([.json(search), .json(#"{"kind":"answer","text":"ok"}"#)])
        let inv = investigation(model, FakeLookups { _ in String(repeating: "x", count: 10_000) })
        let found = await inv.investigate(question: "q", sessions: ["s1"], earlier: nil, onSlow: {})
        let xs = found.notes.filter { $0 == "x" }.count
        XCTAssertLessThanOrEqual(xs, TowerInvestigation.resultLimit)
        XCTAssertGreaterThan(xs, 3_900)
    }
}
