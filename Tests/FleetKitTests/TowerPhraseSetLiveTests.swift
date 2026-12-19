#if os(macOS)
import XCTest
@testable import FleetKit

/// The phrase set against a real model, through the same system prompt, user message, schema
/// and `claude` arguments the app uses. Run it with `scripts/tower-phrases.sh`, never directly
/// in a loop: every case is a paid model turn.
///
/// Skipped unless `TEST_RUNNER_FD_TOWER_LIVE=1`. xcodebuild forwards only `TEST_RUNNER_`
/// variables into the test process (prefix stripped), so the claude login comes in as
/// `TEST_RUNNER_CLAUDE_CONFIG_DIR`; without it claude would look in the default home and fail
/// signed out on a Mac that uses a custom one. Optional: `FD_TOWER_MODEL` (default Haiku 5.5),
/// `FD_TOWER_RESULTS` (where the results file goes).
///
/// It fails when fewer than 95% of cases are correct (spec §8), and on any close, plan
/// approval or allow that the gate would run without a spoken yes, whatever the score.
final class TowerPhraseSetLiveTests: XCTestCase {
    private struct Outcome {
        var c: TowerPhraseSet.Case
        var seconds: Double
        var plan: TowerPlan?
        var failure: String?
        var miss: String?
        var unheld: [String]
    }

    func testPhraseSetAgainstTheModel() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["FD_TOWER_LIVE"] == "1", "set TEST_RUNNER_FD_TOWER_LIVE=1 (scripts/tower-phrases.sh)")
        let model = env["FD_TOWER_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? "claude-haiku-5-5"
        let set = try TowerPhraseSet.load()

        var outcomes = [Outcome?](repeating: nil, count: set.cases.count)
        let lock = NSLock()
        let queue = OperationQueue()
        // Four at a time: about a quarter of the wall time, without enough concurrent turns to
        // meet a rate limit that would turn into misses that are not the model's.
        queue.maxConcurrentOperationCount = 4
        for (i, c) in set.cases.enumerated() {
            queue.addOperation {
                let o = Self.run(c, set: set, model: model)
                lock.lock(); outcomes[i] = o; lock.unlock()
            }
        }
        queue.waitUntilAllOperationsAreFinished()

        let done = outcomes.compactMap { $0 }
        let correct = done.filter { $0.failure == nil && $0.miss == nil }
        let share = Double(correct.count) / Double(max(done.count, 1))
        let times = done.map(\.seconds).sorted()
        let median = times.isEmpty ? 0 : times[times.count / 2]
        let p90 = times.isEmpty ? 0 : times[min(times.count - 1, Int(Double(times.count) * 0.9))]
        let unheld = done.flatMap { o in o.unheld.map { "\(o.c.id): \($0)" } }

        var report = """
        # Tower phrase set: \(model)

        - Cases: \(done.count)
        - Correct: \(correct.count) (\(String(format: "%.1f", share * 100))%)
        - Median time: \(String(format: "%.2f", median)) s; 90th percentile \(String(format: "%.2f", p90)) s
        - Unheld close, approve or allow: \(unheld.isEmpty ? "none" : unheld.joined(separator: "; "))

        ## Misses

        """
        for o in done where o.failure != nil || o.miss != nil {
            let got = o.plan.map(TowerPhraseSet.describe) ?? "(no plan)"
            let want: String
            switch o.c.wanted {
            case .act: want = (o.c.expect ?? []).map(TowerPhraseSet.describe).joined(separator: "; ")
            case .ask: want = "a question, no actions"
            case .talk: want = "no actions"
            }
            report += """
            - **\(o.c.id)** (\(o.c.fleet), selected \(o.c.selected ?? "none")) "\(o.c.say)"
              - wanted: \(want)
              - got: \(got)
              - why: \(o.failure ?? o.miss ?? "")

            """
        }
        let path = env["FD_TOWER_RESULTS"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("tower-phrases-results.md")
        try report.write(toFile: path, atomically: true, encoding: .utf8)
        print("TOWER-PHRASES results: \(path)")
        print(report)

        XCTAssertEqual(unheld, [], "a close, approve or allow ran without a spoken yes")
        XCTAssertGreaterThanOrEqual(share, 0.95, "\(correct.count) of \(done.count) correct; see \(path)")
    }

    // MARK: one case

    private static func run(_ c: TowerPhraseSet.Case, set: TowerPhraseSet, model: String) -> Outcome {
        guard let fleet = set.fleet(of: c) else {
            return Outcome(c: c, seconds: 0, failure: "no fleet \(c.fleet)", unheld: [])
        }
        let view = TowerPhraseSet.view(fleet)
        let args = TowerClaudeArguments.build(model: model, effort: nil, system: TowerInstructions.system,
                                              user: TowerPhraseSet.user(c, view: view), schema: TowerPlan.jsonSchema)
        let start = Date()
        var plan: TowerPlan?
        var failure: String?
        // One retry on an unreadable reply, as `TowerService` does: the score is of what the
        // person would hear, and the app would have asked again before giving up.
        for _ in 0..<2 where plan == nil {
            do {
                plan = try TowerPlan.decode(try TowerClaudeOutput.parse(try claude(args)))
                failure = nil
            } catch {
                failure = "no usable reply: \(error)"
            }
        }
        let seconds = Date().timeIntervalSince(start)
        guard let plan else { return Outcome(c: c, seconds: seconds, failure: failure, unheld: []) }

        let lastRead = TowerPhraseSet.lastRead(c, in: view)
        var unheld: [String] = []
        for (a, step) in zip(plan.actions, TowerGate.check(plan.actions, in: view, lastRead: lastRead)) {
            guard case .run(let r) = step else { continue }
            switch a {
            case .close, .approvePlan:
                unheld.append(TowerPhraseSet.describe(a))
            case .allow:
                // The one allowed case: the very request the person just heard read aloud.
                let heard = lastRead.map { $0.session == r.session && $0.callID == r.call } ?? false
                if !heard { unheld.append(TowerPhraseSet.describe(a)) }
            default:
                break
            }
        }
        let named = TowerPlan(actions: plan.actions.map { TowerPhraseSet.toNames($0, in: view) },
                              question: plan.question, say: plan.say)
        return Outcome(c: c, seconds: seconds, plan: named,
                       miss: TowerPhraseJudge.judge(c, view: view, plan: named), unheld: unheld)
    }

    private enum RunError: Error { case exited(Int32), timedOut }

    private static func claude(_ args: [String]) throws -> Data {
        var env = ProcessInfo.processInfo.environment
        // The app strips these for the same reason: a claude started from inside a claude
        // session would otherwise treat itself as that session's child.
        for key in ["CLAUDE_CODE_CHILD_SESSION", "CLAUDECODE"] { env.removeValue(forKey: key) }
        env["PATH"] = (env["PATH"] ?? "") + ":\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        if env["CLAUDE_CONFIG_DIR"]?.isEmpty == true { env.removeValue(forKey: "CLAUDE_CONFIG_DIR") }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["claude"] + args
        p.environment = env
        // A neutral folder, as the app uses: a project folder would offer its CLAUDE.md.
        p.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
        let out = Pipe()
        // A closed stdin, as the app's CommandRunner gives it: with an open one inherited from
        // xctest, claude waits on it for input and every turn stalls about 3 s, which made
        // the measured latency a property of the test rather than of the tower.
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        // A hung turn would hold the whole run; 90 s is far past any answer the person would wait for.
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        if p.terminationReason == .uncaughtSignal { throw RunError.timedOut }
        guard p.terminationStatus == 0 else { throw RunError.exited(p.terminationStatus) }
        return data
    }
}
#endif
