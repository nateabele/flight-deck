import Dispatch
import FleetKit
import Foundation
import IntakeKit

/// The two lock verbs that hooks run, over the socket: `lock edit-hook`, before each edit an agent
/// makes, and `lock check --staged`, before each commit. They differ in what they do when Flight Deck
/// does not answer, and neither goes through `CLIRunner`, which waits for the fleet's snapshot first.
enum LockHookEntry {
    private enum Answer {
        case reply(WireLockReply)
        case refused(code: String)
        /// No app, or the connection was lost before it answered.
        case unreachable
        /// The agent's sandbox refused the connection, as it will every time.
        case blocked
    }

    // MARK: lock edit-hook

    /// How long an edit may wait. After that it goes ahead, and for `missMemory` no edit waits at all.
    private static let editDeadline = 2.0
    private static let missMemory = 30.0
    /// How long an edit that asks nothing may spend reading its payload.
    private static let drainDeadline = 0.2
    /// A larger payload is not read. The guard still checks the file when it is committed.
    private static let largestPayload = 8 << 20

    /// Ends the process, once. The deadline is on another thread, because the main one can be stuck
    /// reading stdin, so each end holds `lock` from here on and any other waits for the exit.
    private final class Ending: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: URL?

        /// From here the deadline is the app's fault, and is marked at `marker`.
        func asking(marker: URL) { lock.withLock { asked = marker } }

        func allow() -> Never {
            lock.lock()
            _exit(0)
        }

        func deadlinePassed() -> Never {
            lock.lock()
            if let asked { LockHookEntry.mark(asked) }
            _exit(0)
        }

        func deny(_ output: EditHook.Output) -> Never {
            lock.lock()
            if !output.stdout.isEmpty { try? FileHandle.standardOutput.write(contentsOf: Data((output.stdout + "\n").utf8)) }
            if !output.stderr.isEmpty { try? FileHandle.standardError.write(contentsOf: Data((output.stderr + "\n").utf8)) }
            _exit(output.exitCode)
        }
    }

    /// `arguments` are the whole command line, and are parsed here because a mistake in them must not
    /// be a usage error: its exit 2 is how codex is told no. Only a clear "held" denies the edit;
    /// anything else prints nothing and exits 0.
    static func edit(_ arguments: [String], environment: [String: String]) -> Never {
        let invocation = try? CLIArguments.parse(arguments)
        let socket = socketPath(invocation?.socket, environment)
        // The socket is always in the app's state folder.
        let marker = URL(fileURLWithPath: socket).deletingLastPathComponent().appendingPathComponent("locks/edit-hook-slow")
        let waits = !missedRecently(marker)
        let ending = Ending()
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + (waits ? editDeadline : drainDeadline)) { ending.deadlinePassed() }

        // Read whatever comes of it, so that the agent never meets a closed pipe.
        let payload = readInput()
        guard waits, case .lock(.editHook(let agent))? = invocation?.command,
              let payload, let plan = EditHook.plan(agent: agent, stdin: payload) else { ending.allow() }

        var environment = environment
        if agent == .codex {
            // As in `AccountPromptHookEntry`: codex runs hooks in a process that several tabs share, so
            // the thread in the payload is the only true name for this one.
            guard let thread = plan.threadID, UUID(uuidString: thread) != nil else { ending.allow() }
            environment["CODEX_THREAD_ID"] = thread
            environment["FLIGHT_DECK_CALLER"] = nil
            environment["FLIGHT_DECK_SESSION_ID"] = nil
        }
        ending.asking(marker: marker)
        ask(WireLockRequest(op: WireLockRequest.Op.edit, paths: plan.paths), socket: socket, environment: environment) { answer in
            guard case .reply(let reply) = answer, reply.status == LockStatus.held else { ending.allow() }
            ending.deny(EditHook.deny(agent: agent, reason: reply.refusal))
        }
        dispatchMain()
    }

    /// Only a file is a miss, and a date in the future is a clock that was set back.
    private static func missedRecently(_ marker: URL) -> Bool {
        guard let found = try? FileManager.default.attributesOfItem(atPath: marker.path), found[.type] as? FileAttributeType == .typeRegular,
              let date = found[.modificationDate] as? Date else { return false }
        return (0..<missMemory).contains(Date().timeIntervalSince(date))
    }

    /// A new file renamed into place: it writes through no link and waits on no pipe.
    private static func mark(_ marker: URL) {
        let folder = marker.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let new = folder.path + "/.edit-hook-slow-\(getpid())"
        let file = open(new, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard file >= 0 else { return }
        close(file)
        if rename(new, marker.path) != 0 { unlink(new) }
    }

    /// All of stdin, or nil when it is too large or cannot be read. By `read`, because `FileHandle`
    /// raises an exception on a closed descriptor.
    private static func readInput() -> Data? {
        var input = Data(), tooLarge = false
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            if count == 0 { return tooLarge ? nil : input }
            if count < 0 {
                switch errno {
                case EINTR: continue
                case EAGAIN:
                    var waiting = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                    _ = poll(&waiting, 1, 100)
                    continue
                default: return nil
                }
            }
            if tooLarge { continue }
            input.append(contentsOf: buffer[..<count])
            if input.count > largestPayload { tooLarge = true; input = Data() }
        }
    }

    // MARK: lock check --staged

    private static let gitDeadline = 10.0
    private static let checkDeadline = 10.0
    /// A swarm's agent waits this long for an app that is being swapped.
    private static let swapPatience = 20.0
    private static let retryInterval = 0.5
    /// Under the app's 4 MB limit on one request, however the paths are escaped.
    private static let largestBatch = 500_000

    /// **Exit 1 refuses the commit, and every other status allows it.** So 1 is only for a held file,
    /// and, in a swarm's tab (never codex's) in a checkout where a swarm is live, for an app that cannot
    /// be reached.
    static func check(socket: String?, environment: [String: String]) -> Never {
        let socket = socketPath(socket, environment)
        // Not in a codex command: codex's shared process can have the marker of the tab that started it,
        // so a person's own codex tab has it too.
        let isSwarm = environment["FLIGHT_DECK_SWARM"] == "1" && (environment["CODEX_THREAD_ID"] ?? "").isEmpty

        let gitIsStuck = DispatchWorkItem { exit(0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + gitDeadline, execute: gitIsStuck)
        let staged: (checkout: String, paths: [String])
        do {
            staged = try StagedPaths.read(in: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
        } catch {
            writeStderr("flightdeck: lock check: \(error)")
            exit(2)
        }
        gitIsStuck.cancel()

        // Beside the lock tables. Read each time: its swarm may end while the commit waits.
        let live = URL(fileURLWithPath: socket).deletingLastPathComponent().appendingPathComponent("locks/" + LiveCheckouts.fileName)
        func mayRefuse() -> Bool { isSwarm && LiveCheckouts.lists(staged.checkout, at: live) }

        var batches = batches(of: staged.paths)
        let patienceEnds = DispatchTime.now() + swapPatience
        func unreachable() -> Never {
            guard mayRefuse() else { exit(0) }
            writeStderr(LockText.unreachable)
            exit(1)
        }
        var deadline: DispatchWorkItem?
        /// Once for all the batches, and again only when a new app is dialled.
        func startDeadline() {
            deadline?.cancel()
            let passed = DispatchWorkItem { unreachable() }
            deadline = passed
            DispatchQueue.main.asyncAfter(deadline: .now() + checkDeadline, execute: passed)
        }
        func next() {
            guard let paths = batches.first else { exit(0) }
            let request = WireLockRequest(op: WireLockRequest.Op.check, paths: paths, checkout: staged.checkout)
            ask(request, socket: socket, environment: environment) { answer in
                switch answer {
                case .reply(let reply) where reply.status == LockStatus.held:
                    writeStderr(reply.refusal)
                    exit(1)
                case .reply:
                    batches.removeFirst()
                    next()
                // It will never know the question, so asking again later is no way forward.
                case .refused(let code) where LockErrors.noLocks.contains(code): exit(0)
                case .blocked: exit(0)
                case .refused: unreachable()
                case .unreachable:
                    guard mayRefuse(), .now() < patienceEnds else { unreachable() }
                    startDeadline()
                    DispatchQueue.main.asyncAfter(deadline: .now() + retryInterval) { next() }
                }
            }
        }
        startDeadline()
        next()
        dispatchMain()
    }

    private static func batches(of paths: [String]) -> [[String]] {
        var batches: [[String]] = [], size = 0
        for path in paths {
            if batches.isEmpty || size + path.utf8.count > largestBatch { batches.append([]); size = 0 }
            batches[batches.count - 1].append(path)
            size += path.utf8.count
        }
        return batches
    }

    // MARK: The socket

    private static func socketPath(_ flag: String?, _ environment: [String: String]) -> String {
        func given(_ value: String?) -> String? { value?.isEmpty == false ? value : nil }
        let state = given(environment["FLIGHT_DECK_STATE_DIR"]) ?? NSHomeDirectory() + "/Library/Application Support/Flight Deck"
        return given(flag) ?? given(environment["FLIGHT_DECK_CONTROL_SOCKET"]) ?? state + "/control.sock"
    }

    /// One question on a connection of its own, as in `PeerToolEntry.invoke`. `done` is called at most
    /// once, on the main queue; never, when the app never answers.
    private static func ask(_ request: WireLockRequest, socket: String, environment: [String: String], done: @escaping (Answer) -> Void) {
        let client = FleetClient(localCaller: ControlCallerHello.compose(environment: environment))
        var cid: Int?
        func finish(_ answer: Answer) {
            client.onFrame = nil; client.onDisconnect = nil; client.onReady = nil
            client.disconnect()
            done(answer)
        }
        client.onReady = { cid = client.send(.lock(request)) }
        client.onFrame = { frame in
            guard let cid, frame.correlationID == cid else { return }
            switch frame {
            case .lock(_, let reply): finish(.reply(reply))
            case .err(_, let code, _): finish(.refused(code: code))
            default: finish(.refused(code: "unexpected_reply"))
            }
        }
        client.onDisconnect = { finish(CLIRunner.isSandboxRefusal($0) ? .blocked : .unreachable) }
        client.connect(toLocal: socket, lastSeq: 0)
    }
}
