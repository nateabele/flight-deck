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
        case .testingMain: run.mainTip.flatMap { mainTest($0, for: run) }?.run
        default: nil
        }
    }

    /// Main's test at `commit`, if it ran the command that is used now.
    private func mainTest(_ commit: String, for run: LandingRun) -> LandingBook.MainTest? {
        let readiness = readiness(of: run.branch)
        return book.mainTests.last { test in
            guard test.commit == commit else { return false }
            if case .ready(let settings) = readiness { return test.command == settings.gate }
            return true
        }
    }

    /// Whether the tests of its merge all ran this command. The runner keeps each run's own.
    func isTested(_ run: LandingRun, with command: String) -> Bool { run.gates.allSatisfy { gates.command($0) == command } }

    func test(_ run: LandingRun) async -> Bool {
        guard let merge = run.merge, let main = run.mainTip else { return false }
        let isMain = run.stage == .testingMain
        // Another command was approved meanwhile. Not at the end: the old one can go on for hours.
        if case .ready(let settings) = readiness(of: run.branch), !isTested(run, with: settings.gate) {
            apply(.retest(of: merge), to: run.id)
            return true
        }
        guard let test = awaited(run) else { return await start(run, at: isMain ? main : merge, isMain: isMain) }
        switch gates.state(test) {
        case .running:
            return false
        case .timedOut:
            forget(test, of: run)
            fail(run, LandingText.timedOut)
            return false
        case .interrupted:
            return again(test, of: run, or: LandingText.cutOff)
        case .finished(let code):
            // Not a red test: nothing ran, so asking whose fault it is would cost hours and say nothing.
            if let why = gates.whyNothingRan(test) {
                forget(test, of: run)
                fail(run, LandingText.nothingRan(why))
                return false
            }
            // It says something only about the files it ran on, red or green: a red main lets a red branch land.
            if !isMain || mainTest(main, for: run)?.isChecked != true {
                guard let strayed = await git.strayed(from: isMain ? main : merge, in: landing) else {
                    // Somebody removed it: git will never say, and nothing else ends the wait.
                    if !FileManager.default.fileExists(atPath: landing + "/.git") {
                        forget(test, of: run)
                        fail(run, LandingText.folderGone)
                        return false
                    }
                    waits(run, for: .retrying("git does not answer in the landing folder"))
                    return false
                }
                guard let now = current(run), awaited(now) == test else { return true }
                if let why = disturbed(test, strayed) { return again(test, of: run, because: why) }
            }
            if isMain, let i = book.mainTests.firstIndex(where: { $0.run == test }) { book.mainTests[i].isChecked = true }
            return await judge(run, merge: merge, main: main)
        }
    }

    /// Why a run says nothing about its commit, or nil. Tests may rewrite tracked files, such as a lock file or a
    /// snapshot, as long as nobody else can have done it. With nothing changed nobody has to be asked.
    private func disturbed(_ test: UUID, _ strayed: LandingGit.Strayed) -> LandingText.Disturbed? {
        guard !strayed.isNothing else { return nil }
        let files = strayed.isElsewhere ? [] : strayed.files
        // An app that was not there saw nobody. Asked first: a tab that was restored is stamped at the start, and
        // that is no turn.
        if !watched.contains(test) { return .appWasClosed(files: files) }
        let helper = service.helper, since = gates.startedAt(test) ?? .distantPast
        if let tab = users[test] ?? helper?.wasAtWork(project: project, since: since)?.name { return .tab(tab, files: files) }
        return strayed.isElsewhere ? .otherCommit : nil
    }

    /// The run does not count. Another one once, and then the person hears why. A swap of the app is no
    /// reason to stop: somebody who swaps it often would never get a landing.
    private func again(_ test: UUID, of run: LandingRun, because why: LandingText.Disturbed) -> Bool {
        if case .appWasClosed = why { forget(test, of: run) } else if !again(test, of: run, or: why.twice) { return false }
        book[notes: run.id].again = why
        return true
    }

    private func again(_ test: UUID, of run: LandingRun, or why: String) -> Bool {
        forget(test, of: run)
        book[notes: run.id].cutOff += 1
        guard book[notes: run.id].cutOff < 2 else { fail(run, why); return false }
        return true
    }

    /// The test says nothing, so that the next look starts another.
    private func forget(_ test: UUID, of run: LandingRun) {
        book.mainTests.removeAll { $0.run == test }
        if let i = book.runs.firstIndex(where: { $0.id == run.id }) { book.runs[i].gates.removeAll { $0 == test } }
    }

    private func start(_ run: LandingRun, at commit: String, isMain: Bool) async -> Bool {
        guard let settings = settings(for: run) else { return false }
        if let user = folderUser() { waits(run, for: user); return false }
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
        guard readiness(of: run.branch) == .ready(settings), folderUser() == nil else { return true }
        let test: UUID
        do { test = try gates.start(settings.gate, in: landing, environment: environment) } catch {
            return stumble(run, "the tests could not start: \(error)")
        }
        book.tests.insert(test)
        watched.insert(test)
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
        service.sweep()
    }

    private func judge(_ run: LandingRun, merge: String, main: String) async -> Bool {
        guard let settings = settings(for: run) else { return false }
        var results: [GateResult] = []
        for test in run.gates {
            guard case .finished(let code) = gates.state(test) else { continue }
            results.append(await read(test, code, settings.failurePattern))
        }
        var ofMain: GateResult?
        if let test = mainTest(main, for: run), test.isChecked == true, case .finished(let code) = gates.state(test.run) {
            ofMain = await read(test.run, code, settings.failurePattern)
        }
        // The command that these ran must still be the one.
        guard current(run)?.gates == run.gates, readiness(of: run.branch) == .ready(settings), isTested(run, with: settings.gate) else { return true }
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
