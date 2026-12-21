import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Runs the commands of the Integrator's prompts as the prompts print them: the answers in a shell and then
/// through the CLI's own parser, and the git commands in a real repository with a home of its own.
final class LandingPromptCommandsTests: XCTestCase {
    private var root: URL!
    private var environment: [String: String] = [:]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("landing-commands-\(UUID().uuidString)")
        for folder in ["home", "bin", "repo"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") && $0.key != "XDG_CONFIG_HOME" }
        environment["HOME"] = root.appendingPathComponent("home").path
        environment["PATH"] = root.appendingPathComponent("bin").path + ":/usr/bin:/bin"
        environment["OUT"] = root.path
        try Data("[user]\n\tname = t\n\temail = t@t\n[init]\n\tdefaultBranch = main\n".utf8).write(to: root.appendingPathComponent("home/.gitconfig"))
        let fake = root.appendingPathComponent("bin/flightdeck")
        try Data("#!/bin/sh\nprintf '%s\\0' \"$@\" > \"$OUT/args\"\n: > \"$OUT/in\"\n[ -t 0 ] || cat > \"$OUT/in\"\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func shell(_ script: String, _ shell: String = "/bin/sh", line: UInt = #line) throws -> String {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", script]
        process.currentDirectoryURL = root.appendingPathComponent("repo")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(script): \(text)", line: line)
        return text
    }

    private func run(_ stage: LandingStage, source: String = "5d41402abc4b2a76", main: String = "7d793037a0760186") -> LandingRun {
        let now = Date()
        return LandingRun(project: "/p/A", intake: UUID(), swarm: UUID(), title: "History", branch: "fc/history-1a2b3c4d",
                          worktree: "/p/A.fc/history-1a2b3c4d", waves: [2], stage: stage, since: now, startedAt: now,
                          laneTip: source, source: source, mainTip: main, merge: "9e107d9d372bb682")
    }

    /// Each `flightdeck landing …` of a prompt, with its text up to the end of it.
    private func answers(_ prompt: String) -> [String] {
        var found: [String] = [], open = false
        for line in prompt.components(separatedBy: "\n") {
            if open {
                found[found.count - 1] += "\n" + line
                open = line != "LANDING_ANSWER"
            } else if line.hasPrefix("flightdeck landing ") {
                found.append(line)
                open = line.hasSuffix("<<'LANDING_ANSWER'")
            }
        }
        return found
    }

    /// What the app's CLI makes of a command that a shell ran.
    private func parsed(_ command: String, _ name: String) throws -> CLICommand {
        try shell(command, name)
        let args = try Data(contentsOf: root.appendingPathComponent("args")).split(separator: 0, omittingEmptySubsequences: false).dropLast()
            .map { String(decoding: $0, as: UTF8.self) }
        let input = try String(contentsOf: root.appendingPathComponent("in"), encoding: .utf8)
        return try CLIArguments.parse(args, input: .init(readFile: { _ in throw CLIUsageError("no file") }, readStdin: { input })).command
    }

    func testTheAnswersAreReadAsThePromptsPrintThem() throws {
        let about = "9e107d9d372b", side = LandingPrompt.Side()
        let failure = LandingPrompt.failure(run(.triage), logs: [], mainLog: nil, failures: [], tasks: [], undecided: true)
        // What a log can hold.
        let words = "it's \"red\": `touch ran` $(touch ran) $HOME \\n 100% !!\n  - EOF\n--reason"
        for shell in ["/bin/sh", "/bin/zsh"] {
            for prompt in [failure, LandingPrompt.nudge(run(.triage))] {
                let all = answers(prompt)
                XCTAssertEqual(all.count, 3, prompt)
                let filled = all.map {
                    $0.replacingOccurrences(of: "\\n<[^\\n]*>\\n", with: "\n" + NSRegularExpression.escapedTemplate(for: words) + "\n", options: .regularExpression)
                        .replacingOccurrences(of: "<task id>", with: "fd-1").replacingOccurrences(of: "<the fix, in one line, with no quote marks>", with: "Fix the router")
                }
                XCTAssertEqual(try filled.map { try parsed($0, shell) }, [
                    .landing(.blame(tasks: ["fd-1"], reason: words, intake: nil, about: about)),
                    .landing(.file(title: "Fix the router", body: words, intake: nil, about: about)),
                    .landing(.notOurs(reason: words, intake: nil, about: about))])
            }
            for prompt in [LandingPrompt.conflict(run(.conflict), files: ["a.swift"], main: side, branch: side), LandingPrompt.nudge(run(.conflict))] {
                XCTAssertEqual(try answers(prompt).map { try parsed($0, shell) },
                               [.landing(.resolved(intake: nil, about: "5d41402abc4b-7d793037a076"))])
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("repo/ran").path), "a shell ran the text")
    }

    // MARK: git

    private func write(_ text: String, _ path: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent("repo/\(path)"))
    }
    private func lines(_ change: String) -> String { (1...30).map { $0 == 15 ? change : "line \($0)" }.joined(separator: "\n") + "\n" }

    /// The branch's commit is then a merge that an agent settled, and `git log -p` shows nothing of a merge.
    func testTheGitCommandsShowBothSidesOfASecondConflict() throws {
        let odd = "it's here.txt", quoted = "it'\\''s here.txt"
        try write(lines("base"), "f.txt")
        try write(lines("base"), odd)
        try write(lines("rename me"), "old.txt")
        try shell("git init -q && git add . && git commit -qm base && git checkout -qb branch")
        try write(lines("branch one"), "f.txt")
        try shell("git mv old.txt new.txt && git commit -qam 'branch reason'")
        try shell("git checkout -q main")
        try write(lines("main one"), "f.txt")
        try shell("git commit -qam 'main reason' && git checkout -q --detach main")
        try shell("git merge -q --no-ff --no-commit branch || true")
        try write(lines("settled before"), "f.txt")
        try shell("git add -- f.txt && git commit -qm merged && git tag source && git checkout -q main")
        try write(lines("main two"), "f.txt")
        try write(lines("main odd"), odd)
        try write(lines("main edit"), "old.txt")
        try shell("git commit -qam 'main reason two' && git checkout -q --detach main")
        try shell("git merge -q --no-ff --no-commit source || true")
        XCTAssertEqual(try shell("git diff --name-only --diff-filter=U"), "f.txt\n")

        let prompt = LandingPrompt.conflict(run(.conflict), files: ["f.txt", odd], main: .init(), branch: .init())
        let commands = prompt.components(separatedBy: "\n").filter { $0.hasPrefix("git ") }
        guard commands.count == 9 else { return XCTFail("\(commands.count) commands in: \(prompt)") }
        func out(_ index: Int, _ file: String = "f.txt") throws -> String {
            try shell("git --no-pager " + commands[index].dropFirst(4).replacingOccurrences(of: "<file>", with: file))
        }
        let main = try out(0), branch = try out(1)
        XCTAssertTrue(main.contains("+main two") && main.contains("-main one"), main)
        XCTAssertFalse(main.contains("settled before"), main)
        XCTAssertTrue(branch.contains("+settled before") && branch.contains("-main one"), branch)
        XCTAssertFalse(try shell("git --no-pager log -p HEAD..MERGE_HEAD -- f.txt").contains("settled before"), "why it is a diff")
        XCTAssertTrue(try out(2).contains("main reason two"))
        XCTAssertTrue(try out(3).contains("branch reason"))
        XCTAssertEqual(try out(4), "")
        XCTAssertTrue(try out(5).contains("old.txt\tnew.txt"))
        XCTAssertTrue(try out(0, "old.txt").contains("+main edit"), "main's change is under the old name")
        XCTAssertTrue(try out(0, quoted).contains("+main odd"))

        try write(lines("both"), "f.txt")
        _ = try out(6)
        XCTAssertEqual(try out(8), "")
        _ = try out(7, quoted)
        XCTAssertTrue(try shell("git status --short").contains("D  \"it's here.txt\"") || (try shell("git status --short")).contains("D  it's here.txt"))
    }

    func testTheGitCommandsOfAFailureShowTheBranchAndTheTestedFile() throws {
        try write(lines("base"), "f.txt")
        try shell("git init -q && git add . && git commit -qm base && git checkout -qb branch")
        try write(lines("branch one"), "f.txt")
        try shell("git commit -qam 'branch reason' && git checkout -q main")
        try write("other\n", "g.txt")
        try shell("git add . && git commit -qm other && git checkout -q --detach && git merge -q --no-ff -m merged branch && git tag merged && git checkout -q main")
        func commit(_ name: String) throws -> String { try shell("git rev-parse \(name)").trimmingCharacters(in: .whitespacesAndNewlines) }
        var red = run(.triage, main: try commit("main"))
        red.merge = try commit("merged")
        let prompt = LandingPrompt.failure(red, logs: [], mainLog: nil, failures: [], tasks: [], undecided: true)
        let outs = try prompt.components(separatedBy: "\n").filter { $0.hasPrefix("git ") }.map {
            try shell("git --no-pager " + $0.dropFirst(4).replacingOccurrences(of: "<file>", with: "f.txt"))
        }
        guard outs.count == 4 else { return XCTFail("\(outs.count) commands in: \(prompt)") }
        for diff in outs.prefix(2) { XCTAssertTrue(diff.contains("+branch one") && !diff.contains("other"), diff) }
        XCTAssertTrue(outs[2].contains("branch reason"))
        XCTAssertEqual(outs[3], lines("branch one"))
    }
}
