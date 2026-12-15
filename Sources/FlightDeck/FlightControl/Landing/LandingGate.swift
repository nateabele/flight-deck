import Foundation
import IntakeKit

/// The project's tests on a merge, and on main alone where that says whose a failure is. `GateJudge` judges.
extension ProjectLandings {
    /// The number of the landing worktree, for scripts that keep checkouts apart by port. Lanes count from 1,
    /// and the main checkout has none.
    static let folderIndex = 99
    /// Bytes of a log that are read. Of a longer one, the end.
    private nonisolated static let mostLog: UInt64 = 64 << 20

    func testEnvironment() async -> [String: String] {
        var environment = await inputs.environment()
        environment["FLIGHT_DECK_LANE_INDEX"] = String(Self.folderIndex)
        return environment
    }

    /// The test run whose end the landing waits for. Nil when one has to be started.
    func awaited(_ run: LandingRun) -> UUID? {
        switch run.stage {
        case .testing, .retesting: run.gates.count > book[notes: run.id].judged ? run.gates.last : nil
        case .testingMain: run.mainTip.flatMap(mainTest)?.run
        default: nil
        }
    }

    /// Main's test at `commit`, if it ran the command that is used now.
    private func mainTest(_ commit: String) -> LandingBook.MainTest? {
        book.mainTests.last { test in
            guard test.commit == commit else { return false }
            if case .ready(let settings) = inputs.settings(project) { return test.command == settings.gate }
            return true
        }
    }

    func test(_ run: LandingRun) async -> Bool {
        guard let merge = run.merge, let main = run.mainTip else { return false }
        let isMain = run.stage == .testingMain
        guard let test = awaited(run) else { return await start(run, at: isMain ? main : merge, isMain: isMain) }
        switch gates.state(test) {
        case .running:
            return false
        case .timedOut:
            forget(test, of: run)
            fail(run, LandingText.timedOut)
            return false
        case .interrupted:
            forget(test, of: run)
            book[notes: run.id].cutOff += 1
            guard book[notes: run.id].cutOff < 2 else { fail(run, LandingText.cutOff); return false }
            return true
        case .finished(let code):
            // Not a red test: nothing ran, so asking whose fault it is would cost hours and say nothing.
            if code == 125, let why = gates.tail(test, lines: 1).range(of: "Flight Deck: ").map({ String(gates.tail(test, lines: 1)[$0.upperBound...]) }) {
                forget(test, of: run)
                fail(run, why)
                return false
            }
            return await judge(run, merge: merge, main: main)
        }
    }

    /// The test says nothing, so that the next look starts another.
    private func forget(_ test: UUID, of run: LandingRun) {
        book.mainTests.removeAll { $0.run == test }
        if let i = book.runs.firstIndex(where: { $0.id == run.id }) { book.runs[i].gates.removeAll { $0 == test } }
    }

    private func start(_ run: LandingRun, at commit: String, isMain: Bool) async -> Bool {
        guard let settings = settings(for: run) else { return false }
        guard isFolderFree() else { waits(run, for: .lastRun); return false }
        if settings.stack == .shared, let stack = settings.stackName {
            guard let users = locks.take(token: "stack:" + stack, forLanding: book.holder, project: project) else {
                waits(run, for: .retrying("the locks are not known"))
                return false
            }
            guard users.isEmpty else { waits(run, for: .stack(stack, users.map(\.holder.agentName))); return false }
        }
        let environment = await testEnvironment()
        let why = await git.checkOut(commit, in: landing)
        guard current(run) != nil else { return true }
        if let why { return stumble(run, why) }
        // Only what was approved, as it is at this moment.
        guard inputs.settings(project) == .ready(settings) else { return true }
        let test: UUID
        do { test = try gates.start(settings.gate, in: landing, environment: environment) } catch {
            return stumble(run, "the tests could not start: \(error)")
        }
        book.tests.insert(test)
        book.logs[run.intake.uuidString] = test
        if isMain {
            book.mainTests = (book.mainTests + [.init(commit: commit, command: settings.gate, run: test)]).suffix(LandingBook.keptMainTests)
        } else if let i = book.runs.firstIndex(where: { $0.id == run.id }) {
            book.runs[i].gates.append(test)
        }
        waits(run, for: nil)
        noteStart()
        return false
    }

    /// At once after a start: an app that quits now must find the run again.
    private func noteStart() {
        commit()
        gates.sweep(keeping: book.keptRuns)
    }

    private func judge(_ run: LandingRun, merge: String, main: String) async -> Bool {
        guard let settings = settings(for: run) else { return false }
        var results: [GateResult] = []
        for test in run.gates {
            guard case .finished(let code) = gates.state(test) else { continue }
            results.append(await read(test, code, settings.failurePattern))
        }
        var ofMain: GateResult?
        if let test = mainTest(main), case .finished(let code) = gates.state(test.run) {
            ofMain = await read(test.run, code, settings.failurePattern)
        }
        guard current(run)?.gates == run.gates else { return true }
        if ofMain?.exitCode == 0 { book.redMain = nil }
        let verdict = GateJudge.judge(runs: results, main: ofMain)
        switch verdict {
        case .again: book[notes: run.id].judged = run.gates.count
        case .undecided: book[notes: run.id].isUndecided = true
        case .ours: book[notes: run.id].isUndecided = false
        case .mainIsRed(let failures): noteRedMain(main, failures, run)
        case .pass, .testMain: break
        }
        apply(.tested(verdict, of: merge), to: run.id)
        return true
    }

    /// Off the main actor: a log can be huge, and a pattern slow.
    private func read(_ test: UUID, _ code: Int32, _ pattern: String?) async -> GateResult {
        let key = test.uuidString + " " + (pattern ?? "")
        if let known = readings[key] { return known }
        let url = gates.log(test), most = Self.mostLog
        let result = await Task.detached(priority: .utility) { () -> GateResult in
            var text = "", isCut = true
            if let file = try? FileHandle(forReadingFrom: url) {
                defer { try? file.close() }
                let size = (try? file.seekToEnd()) ?? 0
                isCut = size > most
                try? file.seek(toOffset: isCut ? size - most : 0)
                text = String(decoding: (try? file.readToEnd()) ?? Data(), as: UTF8.self)
            }
            var result = GateResult.read(exitCode: code, log: text, pattern: pattern)
            result.cut = result.cut || isCut
            return result
        }.value
        if readings.count > 50 { readings = [:] }
        readings[key] = result
        return result
    }
}
