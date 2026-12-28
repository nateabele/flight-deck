import CryptoKit
import FleetKit
import Foundation
import IntakeKit

/// `fd-factory`: Flight Control's planning, task graph, swarm and landing from a shell.
public enum FactoryCommand {
    struct Usage: Error { let text: String }

    static let help = """
        fd-factory: Flight Control on a server, with no Mac and no window.

          fd-factory swarm  --project DIR --gate CMD [--cap 3] [--launcher mailbox|cli]
                            runs until every task is closed and on main
          fd-factory land   --project DIR --gate CMD       only lands what is closed; starts nothing
          fd-factory status --project DIR [--json]
          fd-factory retry  --project DIR [TASK|LANE]      goes on with what waits for a person

          fd-factory worker next      --project DIR --name X [--wait 600] [--kind task|integrate|seat]
                                      waits for work, takes it and prints it as JSON; exit 4: none came, 5: all is done
          fd-factory worker done      TASK --project DIR [--summary TEXT] [--tokens N] [--seconds N] [--dollars N] [--answer FILE]
          fd-factory worker fail      TASK --project DIR --reason TEXT [--tokens N] [--seconds N] [--dollars N]
          fd-factory worker heartbeat TASK --project DIR
          fd-factory worker run       --project DIR --name X --exec CMD
                                      takes jobs until all is done; CMD runs in the worktree, with the prompt on stdin and FD_TASK, FD_TITLE,
                                      FD_KIND, FD_PROMPT (a file) and FD_ANSWER. Its last line may be {"tokens":N,"dollars":N,"summary":"…"}

        Swarm and land:
          --gate CMD             the project's tests. Each landing runs them on the merge with main
          --setup CMD            run once in each new worktree      --copy GLOB  copied into it (may repeat)
          --failure-pattern RE   group 1 names a failed test in the log   --main BRANCH
          --approve              use the commands in DIR/.flightdeck/lanes.json as they are now, in place of --gate
          --tasks a,b,c          only these                         --stale-after MINUTES (45)
          --agent claude --model NAME   for tasks that name none    --exit-when-stuck   exit 3 when only a person can go on
          --stay                 go on when all is done, for tasks that are filed later; SIGTERM ends it

        Everywhere: --state DIR (or FD_FACTORY_STATE), default ~/.local/state/fd-factory/<project>; --br PATH (or FD_BR).
        --project may be left out inside the project, or one of its lanes.
        """

    struct Arguments {
        var words: [String] = []
        private var values: [String: [String]] = [:]
        private static let flags: Set<String> = ["json", "approve", "exit-when-stuck", "stay", "help", "unconfined"]

        init(_ arguments: [String], known: Set<String>) throws {
            var rest = arguments[...]
            while let next = rest.popFirst() {
                guard next.hasPrefix("--") else { words.append(next); continue }
                var name = String(next.dropFirst(2)), value: String?
                if let equals = name.firstIndex(of: "=") { value = String(name[name.index(after: equals)...]); name = String(name[..<equals]) }
                guard known.contains(name) || ["project", "state", "br", "help"].contains(name) else { throw Usage(text: "there is no --\(name) here") }
                if Self.flags.contains(name) { values[name] = ["yes"]; continue }
                guard let given = value ?? rest.popFirst() else { throw Usage(text: "--\(name) needs a value") }
                values[name, default: []].append(given)
            }
        }
        func has(_ name: String) -> Bool { values[name] != nil }
        func all(_ name: String) -> [String] { values[name] ?? [] }
        subscript(_ name: String) -> String? { values[name]?.last }
        func number<T: LosslessStringConvertible>(_ name: String, as type: T.Type) throws -> T? {
            guard let text = self[name] else { return nil }
            guard let value = T(text) else { throw Usage(text: "--\(name) is not a number: \(text)") }
            return value
        }
    }

    public static func main(_ arguments: [String]) async -> Int32 {
        FactorySignals.watch()
        do {
            var rest = arguments[...]
            guard let command = rest.popFirst(), !["help", "--help", "-h"].contains(command) else { print(help); return arguments.isEmpty ? 2 : 0 }
            let given = Array(rest)
            switch command {
            case "swarm", "land": return try await swarm(given, startsWork: command == "swarm")
            case "status": return try status(given)
            case "retry": return try retry(given)
            case "worker": return try await worker(given)
            default: throw Usage(text: "there is no command \(command)")
            }
        } catch let error as Usage {
            FileHandle.standardError.write(Data("fd-factory: \(error.text)\nRun `fd-factory help`.\n".utf8))
            return 2
        } catch {
            FileHandle.standardError.write(Data("fd-factory: \((error as? LocalizedError)?.errorDescription ?? "\(error)")\n".utf8))
            return 1
        }
    }

    // MARK: Where

    /// The project's main checkout. From inside a lane it is the one that the lane's worktree belongs to.
    static func project(_ a: Arguments) throws -> String {
        let named = a["project"] ?? ProcessInfo.processInfo.environment["FD_PROJECT"] ?? FileManager.default.currentDirectoryPath
        let path = URL(fileURLWithPath: named).standardizedFileURL.path
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", path, "worktree", "list", "--porcelain"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0, let first = text.split(separator: "\n").first, first.hasPrefix("worktree ") else {
            throw Usage(text: "\(path) is not a git repository. Name the project with --project")
        }
        return String(first.dropFirst("worktree ".count))
    }

    static func state(_ a: Arguments, _ project: String) -> URL {
        if let named = a["state"] ?? ProcessInfo.processInfo.environment["FD_FACTORY_STATE"], !named.isEmpty {
            return URL(fileURLWithPath: named, isDirectory: true).standardizedFileURL
        }
        // The name for a person, the digest because two projects may have one name.
        let digest = SHA256.hash(data: Data(project.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return FileSessionPersistence.defaultDirectory().appendingPathComponent("\(LaneNames.slug(URL(fileURLWithPath: project).lastPathComponent))-\(digest)", isDirectory: true)
    }

    /// The one that was installed next to this program, before whatever the PATH has.
    static func br(_ a: Arguments) -> String {
        if let named = a["br"] ?? ProcessInfo.processInfo.environment["FD_BR"] { return named }
        let own = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("br").path
        return own.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "br"
    }

    // MARK: swarm, land

    @MainActor
    private static func swarm(_ given: [String], startsWork: Bool) async throws -> Int32 {
        let a = try Arguments(given, known: ["cap", "launcher", "gate", "setup", "copy", "failure-pattern", "main", "approve", "tasks", "stale-after",
                                             "agent", "model", "exit-when-stuck", "stay"])
        let project = try project(a)
        var options = Factory.Options(project: project, state: state(a, project))
        options.br = br(a)
        options.startsWork = startsWork
        if let cap = try a.number("cap", as: Int.self) {
            guard (1...64).contains(cap) else { throw Usage(text: "--cap is from 1 to 64") }
            options.cap = cap
        }
        if let gate = a["gate"] {
            options.settings = LaneSettings(copy: a.all("copy"), setup: a["setup"], gate: gate, failurePattern: a["failure-pattern"], main: a["main"])
        } else if a.has("setup") || a.has("copy") || a.has("failure-pattern") || a.has("main") { throw Usage(text: "--setup, --copy, --failure-pattern and --main go with --gate") }
        options.approves = a.has("approve")
        options.tasks = a["tasks"].map { Set($0.split(separator: ",").map(String.init)) }
        if let minutes = try a.number("stale-after", as: Double.self) { options.staleAfter = minutes * 60 }
        if let name = a["agent"] {
            guard let agent = AgentID(rawValue: name) else { throw Usage(text: "--agent is one of \(AgentID.allCases.map(\.rawValue).joined(separator: ", "))") }
            options.agent = agent
        }
        if let model = a["model"] { options.model = model }
        options.endsWhenStuck = a.has("exit-when-stuck")
        options.staysOpen = a.has("stay")
        switch a["launcher"] ?? "mailbox" {
        case "mailbox": break
        default: throw Usage(text: "--launcher is mailbox")
        }
        return try await Factory(options).run().rawValue
    }

    // MARK: status, retry

    private static func status(_ given: [String]) throws -> Int32 {
        let a = try Arguments(given, known: ["json"])
        let project = try project(a), state = state(a, project)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: FactoryStatus.url(state)), var status = try? decoder.decode(FactoryStatus.self, from: data) else {
            throw Factory.Failure("nothing has run for \(project) yet (\(state.path))")
        }
        // Not by its pid, which may be another program's by now.
        status.isRunning = isRunning(state)
        if a.has("json") { print(String(decoding: Mailbox.json(status), as: UTF8.self)); return 0 }
        print("\(project): \(status.isFinished ? "finished" : status.isRunning == true ? "running" : "not running")"
            + " · \(status.closed)/\(status.total) closed · \(status.landed) landed · \(status.sentBack) sent back"
            + (status.cost.tokens.map { " · \($0) tokens" } ?? "") + (status.cost.dollars.map { String(format: " · $%.2f", $0) } ?? "")
            + (status.cost.seconds.map { " · \(Int($0 / 60)) min of work" } ?? ""))
        for lane in status.lanes {
            print("  lane \(lane.number)  \(lane.state)  " + [lane.task, lane.landing ?? lane.hold].compactMap { $0 }.joined(separator: " · "))
        }
        for job in status.jobs { print("  \(job.worker.map { "\($0) has" } ?? "waits for a worker:") \(job.task)") }
        for need in status.needsYou { print("  NEEDS YOU  \(need)") }
        return 0
    }

    static func isRunning(_ state: URL) -> Bool {
        let fd = open(state.appendingPathComponent("lock").path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0
    }

    private static func retry(_ given: [String]) throws -> Int32 {
        let a = try Arguments(given, known: [])
        let state = state(a, try project(a)).appendingPathComponent("requests", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        for what in a.words.isEmpty ? [""] : a.words { try Data(what.utf8).write(to: state.appendingPathComponent(UUID().uuidString), options: .atomic) }
        return 0
    }

    // MARK: worker

    private static func worker(_ given: [String]) async throws -> Int32 {
        let a = try Arguments(given, known: ["name", "wait", "kind", "summary", "reason", "tokens", "seconds", "dollars", "answer", "exec"])
        guard let verb = a.words.first else { throw Usage(text: "worker next | done | fail | heartbeat | run") }
        let project = try project(a), state = state(a, project), mailbox = try Mailbox(state: state)
        func task() throws -> String {
            guard a.words.count == 2 else { throw Usage(text: "worker \(verb) needs one task") }
            return a.words[1]
        }
        let kinds = try a["kind"].map { name -> Set<Mailbox.Kind> in
            guard let kind = Mailbox.Kind(rawValue: name) else { throw Usage(text: "--kind is task, integrate or seat") }
            return [kind]
        }
        func report(_ ok: Bool, _ text: String?) throws -> Mailbox.Report {
            .init(ok: ok, text: text, seconds: try a.number("seconds", as: Double.self), tokens: try a.number("tokens", as: Int.self), dollars: try a.number("dollars", as: Double.self))
        }
        switch verb {
        case "next":
            guard let name = a["name"], !name.isEmpty else { throw Usage(text: "worker next needs --name") }
            switch try await WorkerSide.next(mailbox, state, name, wait: try a.number("wait", as: Double.self) ?? 600, kinds) {
            case .job(let job): print(String(decoding: Mailbox.json(job), as: UTF8.self)); return 0
            case .nothing: return 4
            case .over: return 5
            }
        case "done":
            let job = try mailbox.taken(try task())
            if let answer = a["answer"], let to = job.answerFile {
                try Data(contentsOf: URL(fileURLWithPath: answer)).write(to: URL(fileURLWithPath: to), options: .atomic)
            }
            try WorkerSide.commitRest(job)
            _ = try mailbox.finish(job.id, try report(true, a["summary"]))
            print("\(job.task) is done. The factory closes it, tests it with main and lands it, or sends it back.")
        case "fail":
            guard let reason = a["reason"], !reason.isEmpty else { throw Usage(text: "worker fail needs --reason") }
            print("\(try mailbox.finish(try task(), try report(false, reason)).task) goes back.")
        case "heartbeat":
            for note in try mailbox.heartbeat(try task()).notes ?? [] { print(note) }
        case "run":
            guard let name = a["name"], let command = a["exec"] else { throw Usage(text: "worker run needs --name and --exec") }
            return try await WorkerSide.run(mailbox, state, name, command, kinds)
        default: throw Usage(text: "worker next | done | fail | heartbeat | run")
        }
        return 0
    }
}

enum WorkerSide {
    enum Next { case job(Mailbox.Job), nothing, over }

    /// Polls: the mailbox is files, and a worker may be in another container that shares only the folder.
    static func next(_ mailbox: Mailbox, _ state: URL, _ name: String, wait: Double, _ kinds: Set<Mailbox.Kind>?) async throws -> Next {
        let end = Date().addingTimeInterval(wait)
        while true {
            if let job = try mailbox.take(as: name, kinds: kinds) { return .job(job) }
            struct Over: Decodable { var isFinished: Bool }
            if let data = try? Data(contentsOf: FactoryStatus.url(state)), (try? JSONDecoder().decode(Over.self, from: data))?.isFinished == true,
               !FactoryCommand.isRunning(state) { return .over }
            guard Date() < end, !FactorySignals.isStopping else { return .nothing }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// A worker may forget a file. What nobody commits would stop its lane for ever (`SwarmController.finishLane`).
    static func commitRest(_ job: Mailbox.Job) throws {
        guard job.kind == .task else { return }
        func git(_ arguments: [String]) throws -> String {
            let process = Process(), out = Pipe(), err = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "-C", job.worktree] + arguments
            process.standardOutput = out
            process.standardError = err
            try process.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let why = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Factory.Failure("git \(arguments[0]) failed in \(job.worktree): \(why.isEmpty ? text : why)") }
            return text
        }
        let branch = try git(["rev-parse", "--abbrev-ref", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let own = job.branch, branch != own { throw Factory.Failure("\(job.worktree) is on \(branch), not on \(own). Switch back, with your commits, and say done again") }
        guard try !git(["status", "--porcelain"]).isEmpty else { return }
        if (try? git(["config", "user.email"])) == nil { FactoryGit.useOwnName() }
        _ = try git(["add", "-A"])
        _ = try git(["commit", "-m", "\(job.title) (\(job.task))"])
    }

    /// Takes jobs one after the other and runs one command for each, until all is done.
    static func run(_ mailbox: Mailbox, _ state: URL, _ name: String, _ command: String, _ kinds: Set<Mailbox.Kind>?) async throws -> Int32 {
        while !FactorySignals.isStopping {
            guard case .job(let job) = try await next(mailbox, state, name, wait: 5, kinds) else {
                if case .over = try await next(mailbox, state, name, wait: 0, kinds) { return 0 }
                continue
            }
            let report = await perform(job, command, mailbox)
            // The command may have said done itself.
            guard (try? mailbox.taken(job.id)) != nil else { continue }
            if report.ok {
                do { try commitRest(job) } catch {
                    _ = try? mailbox.finish(job.id, .init(ok: false, text: (error as? LocalizedError)?.errorDescription ?? "\(error)", seconds: report.seconds))
                    continue
                }
            }
            _ = try? mailbox.finish(job.id, report)
        }
        return 0
    }

    /// The last line of a command's output may be a JSON object with `tokens`, `dollars` and `summary`.
    private static func perform(_ job: Mailbox.Job, _ command: String, _ mailbox: Mailbox) async -> Mailbox.Report {
        var environment = ProcessInfo.processInfo.environment
        environment["FD_TASK"] = job.task
        environment["FD_JOB"] = job.id
        environment["FD_TITLE"] = job.title
        environment["FD_KIND"] = job.kind.rawValue
        environment["FD_WORKTREE"] = job.worktree
        environment["FD_PROJECT"] = job.project
        environment["FD_ANSWER"] = job.answerFile
        environment["FD_MODEL"] = job.model
        let prompt = FileManager.default.temporaryDirectory.appendingPathComponent("fd-prompt-\(UUID().uuidString)")
        environment["FD_PROMPT"] = prompt.path
        defer { try? FileManager.default.removeItem(at: prompt) }
        let began = Date()
        let beat = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(30)); _ = try? mailbox.heartbeat(job.id) } }
        defer { beat.cancel() }
        do {
            try Data(job.prompt.utf8).write(to: prompt)
            let out = try await SystemCommandRunner().run(executable: "/bin/sh", arguments: ["-c", "exec < \"$FD_PROMPT\"\n" + command],
                                                          cwd: URL(fileURLWithPath: job.worktree, isDirectory: true), environment: environment)
            let text = String(decoding: out.stdout, as: UTF8.self)
            struct Said: Decodable { var tokens: Int?, dollars: Double?, summary: String? }
            let said = text.split(separator: "\n").last.flatMap { try? JSONDecoder().decode(Said.self, from: Data($0.utf8)) }
            let why = out.exitCode == 0 ? said?.summary : "it ended with code \(out.exitCode): \((out.stderr.isEmpty ? text : out.stderr).suffix(600))"
            return .init(ok: out.exitCode == 0, text: why, seconds: Date().timeIntervalSince(began), tokens: said?.tokens, dollars: said?.dollars)
        } catch { return .init(ok: false, text: "it could not start: \(error)", seconds: Date().timeIntervalSince(began)) }
    }
}
