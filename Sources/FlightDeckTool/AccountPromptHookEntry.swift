import Dispatch
import FleetKit
import Foundation

/// `flightdeck account prompt-hook`, the socket half (`AccountPromptHook` decides what a prompt
/// means and what to print). Reads the agent's hook payload, finds the tab, runs `account pick`
/// or `account switch` through the ordinary `CLIRunner`, and prints the block the agent needs.
///
/// Exits 0 with nothing printed on every path that is not an answer: not our prompt, no tab,
/// the app unreachable, or no answer within `deadline`. This runs inside an agent that is also
/// used outside Flight Deck, and a hook that fails or hangs blocks every prompt it sees.
enum AccountPromptHookEntry {
    /// The agent waits on this process before it submits anything. Longer than a healthy answer
    /// (a few ms) by a wide margin, short enough that a wedged app costs one slow prompt.
    private static let deadline: Double = 10

    static func run(agent: AccountPromptHook.Agent, socket: String?, environment: [String: String]) -> Never {
        let stdin = FileHandle.standardInput.readDataToEndOfFile()
        guard let plan = AccountPromptHook.plan(agent: agent, stdin: stdin) else { exit(0) }

        var env = environment
        if let socket { env["FLIGHT_DECK_CONTROL_SOCKET"] = socket }
        let stateDir = env["FLIGHT_DECK_STATE_DIR"] ?? (NSHomeDirectory() + "/Library/Application Support/Flight Deck")
        let socketPath = env["FLIGHT_DECK_CONTROL_SOCKET"] ?? (stateDir + "/control.sock")

        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { exit(0) }

        switch agent {
        case .grok:
            // grok's hook inherits the tab's environment.
            guard let tab = UUID(uuidString: env["FLIGHT_DECK_SESSION_ID"] ?? "") else { exit(0) }
            ask(plan, agent: agent, tab: tab, environment: env, socketPath: socketPath)
        case .codex:
            // codex's hook runs inside the shared app-server, whose environment is whichever
            // tab started it, so it names a tab only by accident (and its token may belong to a
            // closed tab or an earlier run of the app, which would fail `whoami` as invalid).
            // The payload's thread id is the one true fact: present that, and no token.
            guard let thread = plan.threadID, UUID(uuidString: thread) != nil else { exit(0) }
            env["CODEX_THREAD_ID"] = thread
            env["FLIGHT_DECK_CALLER"] = nil
            env["FLIGHT_DECK_SESSION_ID"] = nil
            PeerToolEntry.whoami(environment: env) { result in
                guard case .success(let tab) = result else { exit(0) }
                ask(plan, agent: agent, tab: tab, environment: env, socketPath: socketPath)
            }
        }
        dispatchMain()
    }

    private static func ask(_ plan: AccountPromptHook.Plan, agent: AccountPromptHook.Agent, tab: UUID,
                            environment env: [String: String], socketPath: String) {
        var said: [String] = [], complained: [String] = []
        let runner = CLIRunner(
            invocation: plan.invocation,
            transport: LocalFleetTransport(path: socketPath, caller: ControlCallerHello.compose(environment: env)),
            context: CLIContext(selfID: tab, cwd: FileManager.default.currentDirectoryPath,
                                json: false, isTTY: false, environment: env, socketPath: socketPath),
            out: { said.append($0) },
            err: { complained.append($0) },
            finish: { code in
                let output = AccountPromptHook.output(agent: agent, exitCode: code,
                                                      stdout: said.joined(separator: "\n"),
                                                      stderr: complained.joined(separator: "\n"))
                if !output.stdout.isEmpty { print(output.stdout); fflush(stdout) }
                if !output.stderr.isEmpty { FileHandle.standardError.write(Data((output.stderr + "\n").utf8)) }
                exit(output.exitCode)
            },
            schedule: { delay, action in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action) })
        runner.run()
    }
}
