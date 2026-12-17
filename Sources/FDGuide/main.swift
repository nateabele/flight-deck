import Foundation
import GuideKit

// Thin shell over GuideKit: parse, do one thing, print one JSON object, exit with the contract's
// code (2 usage, 3 no project or brief, 1 anything else). `brief show` prints the file. `brief
// request-confirm` and the stage's `keys`, `show` and `building` print only the sentence `flightdeck`
// answers with, under codes of their own (`FlightDeckCLI.exitCode`). `plan` prints nothing: a person who has
// never seen a terminal watches it run. All rules live in the package.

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

/// Runs the app's CLI with `arguments` and returns its answer. `quietly` without a word of its own.
func relay(_ arguments: [String], quietly: Bool = false) -> Int32 {
    guard let cli = FlightDeckCLI.locate(environment: environment, guideExecutable: Bundle.main.executableURL) else {
        fail("fd-guide: cannot find flightdeck; run this from a Flight Deck tab", code: FlightDeckCLI.unreachable)
    }
    let process = Process()
    (process.executableURL, process.arguments) = (cli, arguments)
    if quietly { (process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice) }
    do {
        try process.run()
    } catch {
        fail("fd-guide: cannot run \(cli.path): \(error.localizedDescription)", code: FlightDeckCLI.unreachable)
    }
    process.waitUntilExit()
    return FlightDeckCLI.exitCode(reason: process.terminationReason, status: process.terminationStatus)
}

func requestConfirm(_ project: GuideProject) -> Never {
    let code = relay(["guide", "confirm-brief", "--project", project.root.path, "--wait"])
    // What the skill said of this can be an hour back by the time there is a product.
    if code == 0 { print("Approved. Build it now. When the product answers on this Mac, run `fd-guide show` with its address: the person sees it only there.") }
    exit(code)
}

func changeStage(_ change: StageChange) -> Never {
    // Refused here already if it is refused at all; the app only checks again. 1 and 3 mean nothing of the stage's.
    let code = relay(["guide", "stage", StageRules.text(change)])
    exit(code == 0 || code == 2 ? code : FlightDeckCLI.unreachable)
}

func refuse(_ error: Error) -> Never {
    fail("fd-guide: \((error as? StageRefusal)?.message ?? error.localizedDescription)", code: 2)
}

/// What the command was given on stdin.
func input() -> String { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }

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
    requestConfirm(requireProject())

case .stage(let change): changeStage(change)

case .keysFromInput:
    do { changeStage(.keys(try PlanInput.keys(in: input()))) } catch { refuse(error) }

case .plan(let name, let ready):
    let project = requireProject(), plan: PlanInput
    do { plan = try PlanInput(name: name, text: input()) } catch { refuse(error) }
    do { try Brief.write(plan.markdown, in: project) } catch {
        // Not 1, which would say that the person wants a change.
        fail("fd-guide: cannot write the plan: \(error.localizedDescription)", code: EX_IOERR)
    }
    // Nothing is said of a tab without a stage: the plan is written, and the reply makes sense by itself.
    if !plan.keys.isEmpty { _ = relay(["guide", "stage", StageRules.text(.keys(plan.keys))], quietly: true) }
    if ready { requestConfirm(project) }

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
