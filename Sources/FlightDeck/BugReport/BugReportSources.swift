import Foundation

/// Everything the report reads from disk, one function per file in the bundle. The list is closed:
/// no folder is ever walked for "whatever is in it".
///
/// What these return is still whole: `BugReportRedactor.redacted` cuts each file to its shape and takes
/// the private data out, and nothing reaches the disk but through it.
///
/// Runs off the main actor and only reads. The app replaces its JSON files whole (`.atomic`), so a
/// plain read gets one version or the next, never half of each; a `.jsonl` file can end in half a
/// line, which the redactor drops. No database is opened: the search index is the user's
/// conversations, and the task graph is asked of the app's memory (`BugReportLiveState`).
struct BugReportSources: Sendable {
    struct Item: Sendable {
        var name: String
        var why: String
        var data: Data
        /// A log, whose oldest lines go first when there is too much.
        var isLog = false
        var limit = 2_000_000
    }

    var places: BugReportCollector.Places
    var snapshot: BugReportSnapshot
    var draft: BugReportDraft
    var now: Date

    private(set) var intakeID: UUID?
    private let intake: [String: Any]?

    init(places: BugReportCollector.Places, snapshot: BugReportSnapshot, draft: BugReportDraft, now: Date) {
        self.places = places; self.snapshot = snapshot; self.draft = draft; self.now = now
        intakeID = draft.intake.flatMap { Self.resolve($0, in: places.state) }
        intake = intakeID.flatMap { Self.object(places.state.appendingPathComponent("intakes/\($0.uuidString)/intake.json"), in: places.state) as? [String: Any] }
    }

    struct Missing: Error { var why: String }

    // MARK: Planning

    func intakeRecord() throws -> Item {
        guard let intake else { throw Missing(why: "the planning request was not found on this Mac") }
        return try json("intake.json", "The planning request this report is about: its state, its settings, how its tasks depend on each other, and any known error. What you asked for, the answers, the tasks' texts and what the planning agent printed are only counted.", intake)
    }

    func rounds() throws -> Item {
        try json("intake-rounds.json", "How each planning round went: which models ran, what failed, the planning notes with the private details Flight Deck recognizes replaced, and where the runner is now.", try known("tape.json"))
    }

    func plan() throws -> Item {
        let folder = try intakeFolder()
        // The checkpoint holds what the person saw; `work` is what the next round is writing.
        let checkpoints = folder.appendingPathComponent("checkpoints")
        let latest = Self.names(in: checkpoints, of: folder).compactMap(Int.init).max()
        let candidates = [latest.map { checkpoints.appendingPathComponent("\($0)/plan.md") }, folder.appendingPathComponent("work/plan.md")].compactMap { $0 }
        guard let data = candidates.lazy.compactMap({ Self.read($0, in: folder, first: 1_500_000) }).first else { throw Missing(why: "this planning request has no plan yet") }
        return Item(name: "intake-plan.md", why: "The plan, with the private details Flight Deck recognizes replaced.", data: data)
    }

    /// One entry per agent run of the request: how it ended and its last words, not its output,
    /// which is the project's source code.
    func seats() throws -> Item {
        let folder = try intakeFolder(), runs = folder.appendingPathComponent("runs")
        let names = Self.names(in: runs, of: folder).sorted()
        let seats: [[String: Any]] = names.suffix(200).map { name in
            let seat = runs.appendingPathComponent(name)
            var out: [String: Any] = ["name": name]
            out["run"] = Self.object(seat.appendingPathComponent("run.json"), in: folder)
            out["activity"] = Self.object(seat.appendingPathComponent("activity.json"), in: folder)
            out["stderr"] = Self.read(seat.appendingPathComponent("stderr"), in: folder, last: 2000).map { String(decoding: $0, as: UTF8.self) }
            out["outputBytes"] = Self.size(seat.appendingPathComponent("stdout"))
            out["resultBytes"] = Self.size(seat.appendingPathComponent("result.json"))
            let tail = Self.read(seat.appendingPathComponent("stdout"), in: folder, last: 64_000).map(Self.objects) ?? []
            // What a run that worked returned is its work.
            out["lastEvents"] = tail.suffix(3).map { event in event["is_error"] as? Bool == true ? event : event.filter { $0.key != "result" } }
            return out
        }
        // When a runner last touched its files is how a stuck one is told from a slow one.
        let watched = ["runner.lock", "tape.json", "commands.jsonl", "work/plan.md", "work/changeset.json", "reestimate-prompt.md",
                       "threads/runner.lock", "threads/runner.exited", "threads/cursor", "threads/commands.jsonl"]
        var files: [String: Any] = [:]
        for name in watched {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path) else { continue }
            files[name] = ["bytes": attributes[.size] as? Int ?? 0, "modified": (attributes[.modificationDate] as? Date).map(Self.stamp) ?? ""]
        }
        var out: [String: Any] = ["runs": seats, "files": files]
        out["accounts"] = Self.object(folder.appendingPathComponent("accounts.json"), in: folder)
        out["calibration"] = Self.object(folder.appendingPathComponent("calibration.json"), in: folder)
        for (key, name) in [("commands", "commands.jsonl"), ("threadCommands", "threads/commands.jsonl")] {
            out[key] = Self.read(folder.appendingPathComponent(name), in: folder, last: 200_000).map(Self.objects)
        }
        return try json("intake-runs.json", "Each agent run of the planning request: start, end, exit code and any known error. What it printed is only counted: no code and no conversation.", out)
    }

    func estimates() throws -> Item {
        let folder = try intakeFolder()
        guard let data = Self.read(folder.appendingPathComponent("estimate-history.jsonl"), in: folder, last: 500_000) else { throw Missing(why: "no time estimates were changed") }
        return Item(name: "intake-estimates.jsonl", why: "How the time estimates of its tasks changed.", data: data, isLog: true)
    }

    // MARK: Tasks

    func swarms() throws -> Item {
        try json("swarms.json", "The groups of agents working on tasks: which task each has, and why a task is waiting. No titles.", try state("swarms.json", "no swarm has run on this Mac"))
    }

    func swarmLog() throws -> Item {
        let swarms = (try? state("swarms.json", ""))?["swarms"] as? [[String: Any]] ?? []
        var ids = (intake?["swarmIDs"] as? [String] ?? [])
        for swarm in swarms {
            guard let id = swarm["id"] as? String, !ids.contains(id) else { continue }
            let tabs = (swarm["agents"] as? [[String: Any]] ?? []).compactMap { $0["session"] as? String }
            if (intakeID != nil && Self.intake(of: swarm) == intakeID) || draft.session.map({ tabs.contains($0.uuidString) }) == true { ids.append(id) }
        }
        var out: [[String: Any]] = []
        for id in ids where UUID(uuidString: id) != nil {
            guard let data = Self.read(places.state.appendingPathComponent("swarm-log/\(id).jsonl"), in: places.state, last: 2_000_000) else { continue }
            for var entry in Self.objects(data) {
                entry["swarm"] = id
                // A need is told in an agent's own words; the rest are the app's.
                if entry["kind"] as? String == "need" { entry["words"] = entry.removeValue(forKey: "detail") }
                out.append(entry)
            }
        }
        guard !out.isEmpty else { throw Missing(why: "no swarm has worked on what this report is about") }
        out.sort { ($0["at"] as? String ?? "") < ($1["at"] as? String ?? "") }
        return Item(name: "swarm-log.jsonl", why: "What those agents were given and when, and what went wrong.", data: Self.lines(out), isLog: true)
    }

    func leases() throws -> Item {
        let leases = try? state("leases.json", ""), reconciler = try? state("reconciler.json", "")
        guard leases != nil || reconciler != nil else { throw Missing(why: "no agent has held a task on this Mac") }
        var out: [String: Any] = [:]
        out["leases"] = leases?["leases"]
        out["since"] = reconciler
        return try json("task-leases.json", "How long each agent has been silent or failing, and how long tasks have waited for an agent.", out)
    }

    // MARK: The rest of the app

    func savedTabs() throws -> Item {
        try json("saved-tabs.json", "The tabs as saved on disk: which agent, its last status, its project as a label. No titles.", try state("sessions.json", "no tabs were saved"))
    }

    func lostMessages() throws -> Item {
        guard let data = Self.read(places.state.appendingPathComponent("lost-messages.jsonl"), in: places.state, last: 200_000) else { throw Missing(why: "no phone message was lost") }
        return Item(name: "lost-messages.jsonl", why: "Phone messages that did not arrive: when, at which step, and how long they were. Not what they said.",
                    data: Self.lines(Self.objects(data).suffix(50)), isLog: true)
    }

    func hostsFile() throws -> Item {
        let paired = (try? state("hosts.json", ""))?["hosts"] as? [[String: Any]] ?? []
        let machines = (try? state("infra.json", ""))?["machines"] as? [[String: Any]] ?? []
        let runs = (try? state("delegation.json", ""))?["runs"] as? [[String: Any]] ?? []
        guard !paired.isEmpty || !machines.isEmpty || !runs.isEmpty else { throw Missing(why: "no other machine is paired") }
        return try json("hosts.json", "Your other machines: a number in place of each name, the kind, the cloud and its region, the cost and any failure, and how the last commands run on them ended. Addresses and commands are left out.",
                        ["hosts": paired, "machines": machines, "runs": Array(runs.suffix(30))])
    }

    func crashReports() throws -> Item {
        var found: [(url: URL, date: Date)] = []
        for folder in places.crashes {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in files where ["ips", "diag", "hang", "spin", "crash"].contains(url.pathExtension) {
                let name = url.lastPathComponent
                guard ["Flight Deck", "flightdeck", "fd-abduco", "fdindex"].contains(where: { name.hasPrefix($0 + "-") || name.hasPrefix($0 + "_") }),
                      let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      now.timeIntervalSince(date) < 14 * 86_400 else { continue }
                found.append((url, date))
            }
        }
        let reports: [[String: Any]] = found.sorted { $0.date > $1.date }.prefix(6).compactMap { file in
            guard let data = Self.read(file.url, in: file.url.deletingLastPathComponent(), first: 4_000_000) else { return nil }
            // The file's own name ends in this Mac's.
            let process = String(file.url.lastPathComponent.prefix { $0 != "_" }.split(separator: "-20").first ?? "")
            var out: [String: Any] = ["process": process, "date": Self.stamp(file.date), "kind": file.url.pathExtension]
            if file.url.pathExtension == "ips" {
                // A line about the report, then the report.
                let parts = data.split(separator: 0x0A, maxSplits: 1)
                out["header"] = parts.first.flatMap { try? JSONSerialization.jsonObject(with: $0) }
                out["crash"] = parts.last.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            } else {
                out["text"] = Self.hangLines(String(decoding: data, as: UTF8.self))
            }
            return out
        }
        guard !reports.isEmpty else { throw Missing(why: "macOS recorded no crash or hang of Flight Deck in the last two weeks") }
        return try json("crashes.json", "Crash and hang reports macOS wrote about Flight Deck in the last two weeks: where in the code it stopped.", ["reports": reports])
    }

    /// A `.diag` is prose with the Mac's serial facts in it, so it too is cut to the lines named here.
    static func hangLines(_ text: String) -> [String] {
        let headings = ["Date/Time", "End time", "OS Version", "Command", "Version", "Event", "Action taken", "Writes", "Writes caused", "Duration", "CPU", "CPU used",
                        "CPU limit", "Limit duration", "Steps", "Hardware model", "Active cpus", "Memory size", "Time Since Boot", "Total CPU Time", "Advisory levels",
                        "Heaviest stack for the target process", "Thread", "Footprint"]
        var lines = text.split(separator: "\n").filter { line in
            if line.range(of: #"^\s+\*?\d+\s+.+\+ \d+.*\[0x"#, options: .regularExpression) != nil { return true }
            return headings.contains { line.trimmingCharacters(in: .whitespaces).hasPrefix($0 + ":") }
        }.map { String($0.prefix(400)) }
        if lines.count > 1500 { lines = Array(lines.prefix(1500)) + ["<\(lines.count - 1500) more lines>"] }
        return lines
    }

    // MARK: The app's log

    /// The end of the log, as many lines as the file has room for, so the work that follows has a
    /// bound whatever was written before them. Nil when there are none.
    static func log(_ lines: [Data], limit: Int = 6_000_000) -> (item: Item, note: String?)? {
        var kept: [Data] = [], bytes = 0
        for line in lines.reversed() {
            autoreleasepool {
                // Longer than any line the app writes, so cut before anything reads it through.
                guard line.count < 200_000, let raw = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let message = raw["eventMessage"] as? String else { return }
                let image = raw["processImagePath"] as? String
                let entry: [String: Any] = [
                    "t": raw["timestamp"] as? String ?? "", "cat": raw["category"] as? String ?? "", "level": raw["messageType"] as? String ?? "", "pid": raw["processID"] as? Int ?? 0,
                    "process": image.map { ($0 as NSString).lastPathComponent } ?? "", "installed": image?.hasPrefix("/Applications/") ?? false, "msg": String(message.prefix(16_000))]
                kept.append(BugReportRedactor.encode(entry, pretty: false))
                bytes += kept.last!.count
            }
            if bytes > limit { break }
        }
        guard !kept.isEmpty else { return nil }
        let dropped = lines.count - kept.count
        return (Item(name: "app-log.jsonl", why: "What Flight Deck wrote to the system log in the last hours. Words it does not know are masked, names of files among them.",
                     data: kept.reversed().reduce(into: Data()) { $0.append($1); $0.append(0x0A) }, isLog: true, limit: limit),
                bytes > limit ? "app-log.jsonl: the oldest \(dropped) lines were left out." : nil)
    }

    // MARK: The conversation

    /// Asked for only when the person turned it on.
    func transcript() throws -> Item {
        guard let url = snapshot.transcript else { throw Missing(why: "this tab has no conversation on disk") }
        guard let data = Self.read(url, in: nil, last: 2_400_000) else { throw Missing(why: "the conversation could not be read") }
        let lines = Self.objects(data).map(Self.shortened)
        guard !lines.isEmpty else { throw Missing(why: "the conversation is in a form this report cannot hold") }
        return Item(name: "transcript.jsonl", why: "The last part of this tab's conversation, because you turned it on. It can hold your code.",
                    data: Self.lines(lines), isLog: true)
    }

    /// Pictures, encrypted reasoning and whole files pasted into a conversation say nothing about
    /// the bug and would fill the report.
    private static func shortened(_ value: Any) -> Any {
        if let string = value as? String { return BugReportShape.clipped(string, 6000) }
        if let list = value as? [Any] { return list.map(shortened) }
        guard let object = value as? [String: Any] else { return value }
        return object.filter { !["signature", "encrypted_content", "data", "thoughtSignature"].contains($0.key) }.mapValues(shortened)
    }

    // MARK: Reading

    private func json(_ name: String, _ why: String, _ value: Any?) throws -> Item {
        guard let value else { throw Missing(why: "it was not in the form this build writes") }
        return Item(name: name, why: why, data: BugReportRedactor.encode(value, pretty: true))
    }

    private func state(_ name: String, _ absent: String) throws -> [String: Any] {
        let url = places.state.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { throw Missing(why: absent) }
        guard let object = Self.object(url, in: places.state) as? [String: Any] else { throw Missing(why: "\(name) is on disk but could not be read as JSON (\(Self.size(url) ?? 0) bytes)") }
        return object
    }

    private func intakeFolder() throws -> URL {
        guard let intakeID, intake != nil else { throw Missing(why: "the planning request was not found on this Mac") }
        return places.state.appendingPathComponent("intakes/\(intakeID.uuidString)")
    }
    private func known(_ name: String) throws -> [String: Any] {
        let folder = try intakeFolder()
        guard let object = Self.object(folder.appendingPathComponent(name), in: folder) as? [String: Any] else { throw Missing(why: "planning has not started its rounds") }
        return object
    }

    /// The id as the app writes it, or the start of one, as the CLI prints it.
    private static func resolve(_ text: String, in state: URL) -> UUID? {
        if let id = UUID(uuidString: text) { return id }
        guard text.count >= 4 else { return nil }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("intakes").path)) ?? []
        let matches = names.filter { $0.lowercased().hasPrefix(text.lowercased()) }.compactMap(UUID.init(uuidString:))
        return matches.count == 1 ? matches[0] : nil
    }

    static func intake(of swarm: [String: Any]) -> UUID? { ((swarm["filter"] as? [String: Any])?["intake"] as? String).flatMap(UUID.init(uuidString:)) }

    static func object(_ url: URL, in folder: URL) -> Any? { read(url, in: folder, first: 30_000_000).flatMap { try? JSONSerialization.jsonObject(with: $0) } }
    static func objects(_ data: Data) -> [[String: Any]] {
        data.split(separator: 0x0A).compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    static func lines(_ objects: [Any]) -> Data {
        objects.reduce(into: Data()) { $0.append(BugReportRedactor.encode($1, pretty: false)); $0.append(0x0A) }
    }
    static func size(_ url: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int }
    static func stamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    /// Nil for anything but a plain file that is really in `folder`. Agents write in a planning
    /// folder, and a link there to `~/.ssh` would put a key in the report under the plan's name. Asked
    /// of the open file, as the path can be made to lead elsewhere between a check and the read; and a
    /// file with a second name is refused, since that name can be the one outside. A conversation has
    /// no `folder`: people keep those behind links of their own.
    static func read(_ url: URL, in folder: URL?, first limit: Int) -> Data? { read(url, in: folder) { handle, _ in try handle.read(upToCount: limit) } }
    static func read(_ url: URL, in folder: URL?, last limit: Int) -> Data? {
        read(url, in: folder) { handle, size in
            try handle.seek(toOffset: UInt64(max(0, size - limit)))
            guard let data = try handle.read(upToCount: limit) else { return nil }
            // The cut lands inside a line, and inside a character.
            guard size > limit, let end = data.firstIndex(of: 0x0A) else { return data }
            return Data(data[data.index(after: end)...])
        }
    }
    private static func read(_ url: URL, in folder: URL?, _ body: (FileHandle, Int) throws -> Data?) -> Data? {
        // Not blocking, as opening a pipe can wait for its writer for ever.
        let file = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (folder == nil ? 0 : O_NOFOLLOW))
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var facts = stat()
        guard fstat(file, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG else { return nil }
        if let folder {
            guard facts.st_nlink == 1, let root = real(folder), let path = path(of: file), path.hasPrefix(root + "/") else { return nil }
        }
        return try? body(handle, Int(facts.st_size)) ?? Data()
    }

    /// What is in `folder`, unless a link in its path leads out of `root`.
    private static func names(in folder: URL, of root: URL) -> [String] {
        guard let root = real(root), let path = real(folder), path.hasPrefix(root + "/") else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    private static func path(of file: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(file, F_GETPATH, &buffer) == 0 ? String(cString: buffer) : nil
    }
    /// As the system names it, in the same words `F_GETPATH` uses (`/private/var`, not `/var`).
    private static func real(_ folder: URL) -> String? {
        let file = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        return path(of: file)
    }
}
