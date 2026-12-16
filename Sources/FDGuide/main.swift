import Foundation
import GuideKit

// Thin shell over GuideKit: parse, do one thing, print one JSON object, exit with the contract's
// code (2 usage, 3 no project or brief, 1 anything else). `brief show` prints the file. `brief
// request-confirm` and the stage's `keys`, `show` and `building` print only the sentence `flightdeck`
// answers with, under codes of their own (`FlightDeckCLI.exitCode`). All rules live in the package.

func emit(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let argv = Array(CommandLine.arguments.dropFirst())
let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let environment = ProcessInfo.processInfo.environment

let invocation: FDGuideInvocation
do {
    invocation = try FDGuideArguments.parse(argv)
} catch let refusal as StageRefusal {
    fail("fd-guide: \(refusal.message)", code: 2)
} catch let error as FDGuideUsageError {
    // A hook that exits 2 BLOCKS in claude, so a malformed hook line must fail open like every
    // other hook error instead of wedging the tab.
    if error.isHook { exit(0) }
    fail("fd-guide: \(error.message)\n\(FDGuideArguments.usage)", code: 2)
} catch {
    fail("fd-guide: \(error)", code: 1)
}

func requireProject() -> GuideProject {
    if let dir = invocation.project { return GuideProject(root: dir) }
    guard let project = GuideProject.current(environment: environment, cwd: cwd) else {
        fail("fd-guide: no project here: no .guide/ folder, or only the home folder's, which is never one", code: 3)
    }
    return project
}

/// Runs the app's CLI with `arguments` and returns its answer.
func relay(_ arguments: [String]) -> Int32 {
    guard let cli = FlightDeckCLI.locate(environment: environment, guideExecutable: Bundle.main.executableURL) else {
        fail("fd-guide: cannot find flightdeck; run this from a Flight Deck tab", code: FlightDeckCLI.unreachable)
    }
    let process = Process()
    (process.executableURL, process.arguments) = (cli, arguments)
    do {
        try process.run()
    } catch {
        fail("fd-guide: cannot run \(cli.path): \(error.localizedDescription)", code: FlightDeckCLI.unreachable)
    }
    process.waitUntilExit()
    return FlightDeckCLI.exitCode(reason: process.terminationReason, status: process.terminationStatus)
}

switch invocation.command {
case .help:
    print(FDGuideArguments.usage)

case .briefStatus:
    let project = invocation.project.map(GuideProject.init(root:)) ?? GuideProject.current(environment: environment, cwd: cwd)
    let context = GuideContext.current(environment: environment, cwd: cwd)
    emit(["guided": context.guided,
          "role": environment["FD_GUIDE_ROLE"] ?? NSNull(),
          "explain": context.explainMore ? "more" : "normal",
          "brief": project.map { Brief.state(in: $0).label } ?? "absent",
          "project": project?.root.path ?? NSNull()])

case .briefShow:
    guard let data = try? Data(contentsOf: requireProject().briefURL) else { fail("fd-guide: no brief", code: 3) }
    FileHandle.standardOutput.write(data)

case .briefConfirm(let via):
    do {
        let confirmation = try Brief.confirm(in: requireProject(), via: via, now: Date())
        emit(["confirmed": true, "digest": confirmation.digest])
    } catch BriefError.noBrief {
        fail("fd-guide: no brief to confirm", code: 3)
    } catch {
        fail("fd-guide: \(error.localizedDescription)", code: 1)
    }

case .briefRequestConfirm:
    exit(relay(["guide", "confirm-brief", "--project", requireProject().root.path, "--wait"]))

case .stage(let change):
    // Refused here already if it is refused at all; the app only checks again. 1 and 3 mean nothing of the stage's.
    let code = relay(["guide", "stage", StageRules.text(change)])
    exit(code == 0 || code == 2 ? code : FlightDeckCLI.unreachable)

case .decide(let what, let why, let instead, let undo):
    do {
        try DecisionLog.append(Decision(date: Date(), what: what, why: why, instead: instead, undo: undo), to: requireProject())
        emit(["logged": true])
    } catch DecisionError.emptyField(let name) {
        fail("fd-guide: --\(name) is empty", code: 2)
    } catch {
        fail("fd-guide: \(error.localizedDescription)", code: 1)
    }

case .gateJudge(let raisedNeed):
    let text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    if let verdict = TurnJudge.judge(finalText: text, raisedNeedThisTurn: raisedNeed) {
        emit(["pass": false, "rule": verdict.rule.rawValue, "reason": verdict.reason])
    } else {
        emit(["pass": true])
    }

case .hook(let hook, let agent):
    let stdin = FileHandle.standardInput.readDataToEndOfFile()
    let result = HookRunner.run(hook, agent: agent, stdin: stdin, environment: environment, cwd: cwd)
    FileHandle.standardOutput.write(result.stdout)
    exit(result.exitCode)
}
