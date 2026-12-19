import Foundation

/// Everything this Mac has a name for, so that a report can use labels instead. Read from the app's
/// own files, the ones a report never includes among them: a machine destroyed last month is named
/// only in the cost ledger, and still in the log.
extension BugReportRedactor.Identity {
    static func gathered(_ who: Self, state: URL, snapshot: BugReportSnapshot) -> Self {
        var who = who
        let files = StateFiles(state)
        who.projects = projects(files, snapshot)
        who.hosts = hosts(files, snapshot)
        who.accounts = accounts(files, snapshot)
        who.pools = numbered(files.leases.compactMap { $0["pool"] as? String } + files.swarms.flatMap { (($0["poolCaps"] as? [String: Any]) ?? [:]).keys.sorted() }
            + snapshot.pools.flatMap { [$0.id, $0.label] }, as: "pool", same: Dictionary(snapshot.pools.map { ($0.label, $0.id) }) { first, _ in first })
        who.worktrees = numbered(worktrees(files, projects: who.projects), as: "worktree")
        let live = try? JSONSerialization.jsonObject(with: snapshot.live)
        for object in [files.sessions, files.file("swarms.json"), files.file("leases.json"), files.file("hosts.json"), files.file("infra.json"), files.file("reconciler.json"), live] as [Any?] {
            collect(object, &who.issued)
        }
        who.issued.formUnion(files.intakes.map { $0.id.uuidString.lowercased() })
        for message in files.lostMessages { collect(message, &who.issued) }
        return who
    }

    /// The app's files, each read once.
    private struct StateFiles {
        let root: URL, sessions: Any?, swarms: [[String: Any]], runs: [[String: Any]], intakes: [(id: UUID, record: [String: Any], accounts: [String: Any])], lostMessages: [[String: Any]]

        init(_ state: URL) {
            root = state
            func read(_ name: String) -> [String: Any]? { BugReportSources.object(state.appendingPathComponent(name), in: state) as? [String: Any] }
            sessions = read("sessions.json")
            swarms = read("swarms.json")?["swarms"] as? [[String: Any]] ?? []
            runs = read("delegation.json")?["runs"] as? [[String: Any]] ?? []
            intakes = ((try? FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("intakes").path)) ?? []).sorted().compactMap { name in
                UUID(uuidString: name).map { ($0, read("intakes/\(name)/intake.json") ?? [:], read("intakes/\(name)/accounts.json")?["agents"] as? [String: Any] ?? [:]) }
            }
            lostMessages = BugReportSources.read(state.appendingPathComponent("lost-messages.jsonl"), in: state, last: 200_000).map(BugReportSources.objects) ?? []
        }
        func file(_ name: String) -> Any? { BugReportSources.object(root.appendingPathComponent(name), in: root) }
        func list(_ name: String, _ key: String) -> [[String: Any]] { (file(name) as? [String: Any])?[key] as? [[String: Any]] ?? [] }

        var agents: [[String: Any]] { swarms.flatMap { $0["agents"] as? [[String: Any]] ?? [] } }
        var leases: [[String: Any]] { (agents + intakes.flatMap { $0.accounts.values.compactMap { $0 as? [String: Any] } }).compactMap { $0["lease"] as? [String: Any] } }
    }

    /// Every id in the app's own files. One that is a whole value was given by the app or an agent: a
    /// person's text is never only that.
    private static func collect(_ value: Any?, _ ids: inout Set<String>) {
        switch value {
        case let string as String: if UUID(uuidString: string) != nil { ids.insert(string.lowercased()) }
        case let list as [Any]: for item in list { collect(item, &ids) }
        case let object as [String: Any]: for (key, item) in object { collect(key, &ids); collect(item, &ids) }
        default: break
        }
    }

    /// `name` → `pool-3`, in the order given. `same` is another name for one already there.
    private static func numbered(_ names: [String], as kind: String, same: [String: String] = [:]) -> [String: String] {
        var labels: [String: String] = [:], count = 0
        for name in names where !name.isEmpty && labels[name] == nil {
            if let other = same[name], let label = labels[other] { labels[name] = label; continue }
            count += 1
            labels[name] = "\(kind)-\(count)"
        }
        return labels
    }

    // MARK: Projects

    /// Every project this Mac knows of, so that none is named: the sidebar's, those of every planning
    /// request and swarm, and those opened before.
    private static func projects(_ files: StateFiles, _ snapshot: BugReportSnapshot) -> [BugReportRedactor.Project] {
        var paths: [String] = [snapshot.subjectProject].compactMap { $0 } + snapshot.projects
        var prefixes: [String: Set<String>] = [:]
        paths += ((files.sessions as? [String: Any])?["projects"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        paths += (files.file("known-projects.json") as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        for intake in files.intakes {
            guard let path = intake.record["projectPath"] as? String else { continue }
            paths.append(path)
            let tasks = ((intake.record["release"] as? [String: Any])?["idMap"] as? [String: String])?.values.map { $0 } ?? []
            prefixes[path, default: []].formUnion(tasks.compactMap(taskPrefix))
        }
        for swarm in files.swarms {
            guard let path = swarm["project"] as? String else { continue }
            paths.append(path)
            let tasks = ((swarm["filter"] as? [String: Any])?["tasks"] as? [String] ?? []) + (swarm["ranking"] as? [String] ?? [])
                + (swarm["agents"] as? [[String: Any]] ?? []).flatMap { [$0["task"] as? String, $0["lastTask"] as? String].compactMap { $0 } }
            prefixes[path, default: []].formUnion(tasks.compactMap(taskPrefix))
        }
        paths += files.runs.compactMap { ($0["snapshot"] as? [String: Any])?["repoRoot"] as? String }
        paths += files.list("infra.json", "machines").compactMap { $0["repoRoot"] as? String }

        // Two projects can share a prefix; the report's own keeps its task ids readable.
        let own = snapshot.subjectProject.flatMap { prefixes[$0] } ?? []
        var seen: Set<String> = [], out: [BugReportRedactor.Project] = []
        for path in paths {
            let path = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
            // The home folder itself is a project for some; it becomes `~` like any other mention.
            guard path.hasPrefix("/"), path != "/", path != NSHomeDirectory(), seen.insert(path.lowercased()).inserted else { continue }
            // `project-1` means "the one this is about", so without one the count starts at 2.
            let isSubject = path == snapshot.subjectProject
            out.append(.init(path: path, label: isSubject ? "project-1" : "project-\(out.count + (snapshot.subjectProject == nil ? 2 : 1))",
                             isSubject: isSubject, taskPrefixes: isSubject ? own : (prefixes[path] ?? []).subtracting(own)))
        }
        return out
    }

    /// `tessera` of `tessera-h0n` and of `tessera-h0n.3`.
    private static func taskPrefix(_ id: String) -> String? { id.lastIndex(of: "-").map { String(id[..<$0]) } }

    // MARK: Machines, accounts, worktrees

    private static func hosts(_ files: StateFiles, _ snapshot: BugReportSnapshot) -> [String: String] {
        var labels: [String: String] = [:], count = 0
        for host in files.list("hosts.json", "hosts") {
            count += 1
            let addresses = (host["endpoints"] as? [String] ?? []).map { String($0.prefix { $0 != ":" }) }.filter { $0.contains(where: \.isLetter) }
            for name in [host["name"] as? String, host["serviceName"] as? String].compactMap({ $0 }) + addresses where labels[name] == nil { labels[name] = "host-\(count)" }
        }
        let others = snapshot.hostNames + files.list("infra.json", "machines").compactMap { $0["name"] as? String } + files.runs.compactMap { $0["host"] as? String }
            + files.list("infra-ledger.json", "segments").compactMap { $0["name"] as? String } + files.list("infra-provenance.json", "resources").compactMap { $0["machine"] as? String }
        for name in others where labels[name] == nil && name != "local" && !name.isEmpty {
            count += 1
            labels[name] = "host-\(count)"
        }
        return labels
    }

    /// The snapshot's come first, in the order Settings lists them. A lease can name one that Settings
    /// has no more.
    private static func accounts(_ files: StateFiles, _ snapshot: BugReportSnapshot) -> [BugReportRedactor.Account] {
        var accounts = snapshot.accounts
        func add(_ id: String?, _ name: String?) {
            let names = [name].compactMap { $0 }.filter { !$0.isEmpty }
            // The swarm's log has a name and no id.
            if let at = accounts.firstIndex(where: { account in id.map { account.id.lowercased() == $0 } ?? account.names.contains { names.contains($0) } }) {
                accounts[at].names += names.filter { !accounts[at].names.contains($0) }
            } else if id != nil || !names.isEmpty {
                accounts.append(.init(id: id ?? UUID().uuidString, label: "account-\(accounts.count + 1)", names: names))
            }
        }
        for lease in files.leases {
            let account = lease["account"] as? [String: Any]
            add((account?["id"] as? String)?.lowercased(), account?["label"] as? String)
        }
        for case let agent as [String: Any] in files.intakes.flatMap({ $0.accounts.values }) { add((agent["accountID"] as? String)?.lowercased(), agent["label"] as? String) }
        for swarm in files.swarms {
            guard let id = (swarm["id"] as? String).flatMap(UUID.init(uuidString:)) else { continue }
            let log = BugReportSources.read(files.root.appendingPathComponent("swarm-log/\(id.uuidString).jsonl"), in: files.root, last: 2_000_000).map(BugReportSources.objects) ?? []
            for entry in log { for key in ["fromAccount", "toAccount"] { if let name = entry[key] as? String { add(nil, name) } } }
        }
        return accounts
    }

    /// The folders agents work in beside a project, named for what they work on.
    private static func worktrees(_ files: StateFiles, projects: [BugReportRedactor.Project]) -> [String] {
        let known = Set(projects.map(\.path)), named = Set(projects.map { BugReportNames.fold(($0.path as NSString).lastPathComponent) })
        let tabs = (files.sessions as? [String: Any])?["sessions"] as? [[String: Any]] ?? []
        let folders = tabs.flatMap { [$0["workingDirectory"] as? String, $0["transcriptDirectory"] as? String] } + files.runs.map { $0["worktree"] as? String }
        var seen: Set<String> = []
        return (folders.compactMap { $0 }.compactMap { folder -> String? in
            if let range = folder.range(of: "/worktrees/") { return folder[range.upperBound...].split(separator: "/").first.map(String.init) }
            // A tab can also stand in a folder of its project, and that is called `src`.
            return folder == NSHomeDirectory() || known.contains { folder == $0 || folder.hasPrefix($0 + "/") } ? nil : (folder as NSString).lastPathComponent
        }
            + files.runs.compactMap { ($0["snapshot"] as? [String: Any])?["worktreeName"] as? String })
            .filter { !named.contains(BugReportNames.fold($0)) && seen.insert($0).inserted }
    }
}
