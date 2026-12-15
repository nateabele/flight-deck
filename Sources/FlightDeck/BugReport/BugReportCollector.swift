import CryptoKit
import Foundation

/// Gathers one report into a private folder and zips it. It only prepares: it makes no network
/// call and never sends, so a collected report goes nowhere until the person presses Send.
@MainActor
final class BugReportCollector: BugReportCollecting {
    struct Places: Sendable {
        /// `~/Library/Application Support/Flight Deck`.
        var state: URL
        var reports: URL
        var crashes: [URL]
    }

    private let places: Places
    private let log: any BugReportLogReading
    private let identity: BugReportRedactor.Identity
    private let sizeLimit: Int
    private let now: @Sendable () -> Date
    private let snapshot: (BugReportDraft) -> BugReportSnapshot

    init(places: Places, log: any BugReportLogReading, identity: BugReportRedactor.Identity, sizeLimit: Int = 20_000_000,
         now: @escaping @Sendable () -> Date = { Date() }, snapshot: @escaping (BugReportDraft) -> BugReportSnapshot) {
        self.places = places; self.log = log; self.identity = identity; self.sizeLimit = sizeLimit; self.now = now; self.snapshot = snapshot
    }

    /// The app's own. `fleet` is asked for at each report, as it is built after the store.
    static func live(store: SessionStore, fleet: @escaping @MainActor () -> FleetService? = { FleetService.current }) -> BugReportCollector {
        BugReportCollector(places: livePlaces(), log: BugReportUnifiedLog(), identity: .thisMac()) { [weak store] draft in
            store.map { BugReportSnapshot.take(draft, store: $0, fleet: fleet()) } ?? BugReportSnapshot()
        }
    }

    static func livePlaces() -> Places {
        let state = FlightDeckApp.stateDirectory() ?? FileSessionPersistence.defaultDirectory()
        let mine = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        return Places(state: state, reports: state.appendingPathComponent("Bug Reports", isDirectory: true),
                      crashes: [mine, mine.appendingPathComponent("Retired"), URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")])
    }

    func discard(_ bundle: BugReportBundle) { BugReportFolder.remove(bundle) }

    /// Whether a folder's name is an ordinary lower-case word, by the list macOS ships. Names of
    /// people and places are capitalised in it and so do not count.
    nonisolated static func isOrdinary(_ name: String) -> Bool {
        let name = name.lowercased()
        return [name, name.hasSuffix("s") ? String(name.dropLast()) : name].contains(where: words.contains)
    }
    nonisolated private static let words = Set(((try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))

    nonisolated static func prune(_ reports: URL, now: Date) { BugReportFolder.prune(reports, now: now) }

    func collect(_ draft: BugReportDraft) async throws -> BugReportBundle {
        // Memory is read here, in one go, so its facts are of one moment; the rest happens elsewhere.
        let snapshot = snapshot(draft)
        let work = Work(places: places, log: log, identity: identity, sizeLimit: sizeLimit, now: now(), snapshot: snapshot, draft: draft)
        let task = Task.detached(priority: .userInitiated) { try await work.run() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// One collection, off the main actor.
    private struct Work: Sendable {
        let places: Places, log: any BugReportLogReading, identity: BugReportRedactor.Identity, sizeLimit: Int, now: Date
        let snapshot: BugReportSnapshot, draft: BugReportDraft

        typealias Item = BugReportSources.Item
        /// What one source may take before the report goes on without it.
        static let patience: TimeInterval = 15

        func run() async throws -> BugReportBundle {
            BugReportFolder.prune(places.reports, now: now)
            let places = places, snapshot = snapshot, draft = draft, now = now, identity = identity
            // Without the labels nothing could be collected safely, so this one is not optional.
            guard let prepared = await Self.within(Self.patience, { () -> (BugReportSources, BugReportRedactor) in
                let hosts = Self.hostLabels(places.state, live: snapshot.hostNames)
                var who = identity
                who.hosts = hosts
                who.projects = Self.projects(places.state, snapshot)
                return (BugReportSources(places: places, snapshot: snapshot, draft: draft, hosts: hosts, now: now), BugReportRedactor(who))
            }) else { throw BugReportError.nothingToCollect }
            let (sources, redactor) = prepared

            var items: [Item] = [], trimmed: [String] = [], leftOut: [String] = []
            func add(_ name: String, _ source: @escaping @Sendable () throws -> Item) async {
                let result = await Self.within(Self.patience) { () -> Result<Item, Error> in Result { try source() } }
                switch result {
                case .success(let item)?: items.append(item)
                case .failure(let error as BugReportSources.Missing)?: leftOut.append("\(name): \(error.why).")
                case .failure(let error)?: leftOut.append("\(name): \(error.localizedDescription)")
                case nil: leftOut.append("\(name): reading it took too long.")
                }
            }

            await add("live-state.json") {
                guard !snapshot.live.isEmpty else { throw BugReportSources.Missing(why: "the app's state could not be read") }
                return Item(name: "live-state.json", why: "What Flight Deck has in memory right now: each tab's status and what it waits for, accounts by label, and settings. No titles and no messages.",
                            data: BugReportLiveState.completed(snapshot))
            }
            if draft.intake != nil {
                await add("intake.json") { try sources.intakeRecord() }
                if sources.intakeID != nil {
                    await add("intake-rounds.json") { try sources.rounds() }
                    await add("intake-seats.json") { try sources.seats() }
                    await add("intake-plan.md") { try sources.plan() }
                    await add("intake-estimates.jsonl") { try sources.estimates() }
                }
            }
            await add("swarms.json") { try sources.swarms() }
            if draft.intake != nil || draft.session != nil { await add("swarm-log.jsonl") { try sources.swarmLog() } }
            await add("task-leases.json") { try sources.leases() }
            await add("saved-tabs.json") { try sources.savedTabs() }
            await add("lost-messages.jsonl") { try sources.lostMessages() }
            await add("hosts.json") { try sources.hostsFile() }
            await add("crashes.json") { try sources.crashReports() }

            let (lines, notes) = await log.read()
            trimmed += notes
            let entries = lines.compactMap(BugReportUnifiedLog.entry)
            if entries.isEmpty { leftOut.append("app-log.jsonl: the system log has no lines from Flight Deck.") } else {
                items.append(Item(name: "app-log.jsonl", why: "What Flight Deck wrote to the system log in the last hours. File names are masked.",
                                  data: BugReportSources.lines(entries), isLog: true, limit: 6_000_000))
            }
            if draft.includesTranscript {
                await add("transcript.jsonl") { try sources.transcript() }
            } else {
                leftOut.append("transcript.jsonl: the conversation is not included, because you did not turn it on.")
            }
            guard !items.isEmpty else { throw BugReportError.nothingToCollect }

            for index in items.indices { items[index].name = BugReportFolder.entryName(items[index].name) }

            // Redaction is the last thing done to each file. After it, lines are only removed.
            for index in items.indices {
                try Task.checkCancellation()
                items[index].data = redactor.file(items[index].data, named: items[index].name)
            }
            try trim(&items, &trimmed, &leftOut)
            let report = redactor.file(Self.report(draft, items, trimmed, leftOut, sources.intakeID != nil), named: "report.json")
            return try await write([Item(name: "report.json", why: "What this report holds and what was left out.", data: report)] + items)
        }

        // MARK: Size

        private func trim(_ items: inout [Item], _ trimmed: inout [String], _ leftOut: inout [String]) throws {
            func cut(_ index: Int, to limit: Int) {
                let before = items[index].data.count
                guard before > limit else { return }
                let name = items[index].name
                if items[index].isLog {
                    items[index].data = Self.newest(items[index].data, limit)
                    trimmed.append("\(name): the oldest \((before - items[index].data.count) / 1000) KB were cut.")
                } else if name.hasSuffix(".md") {
                    items[index].data = Data(String(decoding: items[index].data.prefix(limit), as: UTF8.self).utf8)
                    trimmed.append("\(name): the last \((before - limit) / 1000) KB were cut.")
                } else {
                    // Half a JSON file is no file.
                    leftOut.append("\(name): it is too large (\(before / 1000) KB).")
                    items[index].data = Data()
                }
            }
            for index in items.indices { cut(index, to: items[index].limit) }
            let budget = sizeLimit - min(200_000, sizeLimit / 4) // kept for report.json
            for index in items.indices.filter({ items[$0].isLog }).sorted(by: { items[$0].data.count > items[$1].data.count }) {
                let total = items.reduce(0) { $0 + $1.data.count }
                if total > budget { cut(index, to: max(0, items[index].data.count - (total - budget))) }
            }
            items.removeAll { $0.data.isEmpty }
            let total = items.reduce(0) { $0 + $1.data.count }
            if total > budget { throw BugReportError.tooLarge(bytes: total) }
        }

        private static func newest(_ data: Data, _ limit: Int) -> Data {
            guard data.count > limit else { return data }
            let tail = data.suffix(limit)
            guard let end = tail.firstIndex(of: 0x0A) else { return Data() }
            return Data(tail[tail.index(after: end)...])
        }

        // MARK: Writing

        private static func report(_ draft: BugReportDraft, _ items: [Item], _ trimmed: [String], _ leftOut: [String], _ hasIntake: Bool) -> Data {
            var about: [String: Any] = [
                "id": draft.id.uuidString.lowercased(), "kind": draft.kind.rawValue, "area": draft.area.rawValue, "title": draft.title,
                "description": draft.description, "includesTranscript": draft.includesTranscript,
                // The address itself travels in the request, where it is needed, and not in here.
                "contactGiven": draft.contact?.isEmpty == false,
            ]
            about["tab"] = draft.session?.uuidString
            about["intake"] = draft.intake
            let app = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(BugReportApp.current))) ?? [:]
            return BugReportRedactor.encode([
                "v": 1, "collectedAt": BugReportSources.stamp(Date()), "app": app, "draft": about,
                "files": items.map { ["name": $0.name, "bytes": $0.data.count, "why": $0.why] as [String: Any] },
                "trimmed": trimmed, "leftOut": leftOut,
                "redaction": "Secrets, environment values, names, e-mail addresses, addresses of machines and file paths were taken out. Other projects and machines appear as project-2, host-1 and so on; project-1 is the one this report is about.",
            ], pretty: true)
        }

        private func write(_ items: [Item]) async throws -> BugReportBundle {
            let folder = try BugReportFolder.make(in: places.reports)
            let bundle = { (sha: String) in
                BugReportBundle(directory: folder.files, files: items.map { BugReportFile(name: $0.name, bytes: $0.data.count, why: $0.why) }, zip: folder.zip, sha256: sha)
            }
            do {
                for item in items { try item.data.write(to: folder.files.appendingPathComponent(item.name)) }
                // Without resource forks or extended attributes, which can carry where a file came from.
                let zipped = await BugReportCommand.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", "--noacl", folder.files.path, folder.zip.path], seconds: 60)
                guard zipped.status == 0 else { throw CocoaError(.fileWriteUnknown) }
                try Task.checkCancellation()
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.zip.path)
                let digest = SHA256.hash(data: try Data(contentsOf: folder.zip))
                return bundle(digest.map { String(format: "%02x", $0) }.joined())
            } catch {
                BugReportFolder.remove(bundle(""))
                throw error
            }
        }

        // MARK: Labels

        /// Every project this Mac knows of, so that none is named: the sidebar's, those of every
        /// planning request and swarm, and those opened before.
        private static func projects(_ state: URL, _ snapshot: BugReportSnapshot) -> [BugReportRedactor.Project] {
            var paths: [String] = [snapshot.subjectProject].compactMap { $0 } + snapshot.projects
            var prefixes: [String: Set<String>] = [:]
            func file(_ name: String) -> Any? { BugReportSources.object(state.appendingPathComponent(name)) }
            for project in (file("sessions.json") as? [String: Any])?["projects"] as? [[String: Any]] ?? [] { paths += [project["path"] as? String].compactMap { $0 } }
            for project in file("known-projects.json") as? [[String: Any]] ?? [] { paths += [project["path"] as? String].compactMap { $0 } }
            let intakes = (try? FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("intakes").path)) ?? []
            for id in intakes where UUID(uuidString: id) != nil {
                guard let intake = file("intakes/\(id)/intake.json") as? [String: Any], let path = intake["projectPath"] as? String else { continue }
                paths.append(path)
                let tasks = ((intake["release"] as? [String: Any])?["idMap"] as? [String: String])?.values.map { $0 } ?? []
                prefixes[path, default: []].formUnion(tasks.compactMap(taskPrefix))
            }
            for swarm in (file("swarms.json") as? [String: Any])?["swarms"] as? [[String: Any]] ?? [] {
                guard let path = swarm["project"] as? String else { continue }
                paths.append(path)
                let tasks = ((swarm["filter"] as? [String: Any])?["tasks"] as? [String] ?? []) + (swarm["ranking"] as? [String] ?? [])
                    + (swarm["agents"] as? [[String: Any]] ?? []).flatMap { [$0["task"] as? String, $0["lastTask"] as? String].compactMap { $0 } }
                prefixes[path, default: []].formUnion(tasks.compactMap(taskPrefix))
            }
            for run in (file("delegation.json") as? [String: Any])?["runs"] as? [[String: Any]] ?? [] {
                paths += [(run["snapshot"] as? [String: Any])?["repoRoot"] as? String].compactMap { $0 }
            }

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
                                 isSubject: isSubject, taskPrefixes: isSubject ? own : (prefixes[path] ?? []).subtracting(own),
                                 nameIsOrdinary: BugReportCollector.isOrdinary((path as NSString).lastPathComponent)))
            }
            return out
        }

        /// `tessera` of `tessera-h0n` and of `tessera-h0n.3`.
        private static func taskPrefix(_ id: String) -> String? { id.lastIndex(of: "-").map { String(id[..<$0]) } }

        private static func hostLabels(_ state: URL, live: [String]) -> [String: String] {
            func names(_ file: String, _ list: String) -> [String] {
                ((BugReportSources.object(state.appendingPathComponent(file)) as? [String: Any])?[list] as? [[String: Any]] ?? [])
                    .flatMap { [$0["name"] as? String, $0["serviceName"] as? String].compactMap { $0 } }
            }
            var labels: [String: String] = [:], count = 0
            let paired = (BugReportSources.object(state.appendingPathComponent("hosts.json")) as? [String: Any])?["hosts"] as? [[String: Any]] ?? []
            for host in paired {
                count += 1
                for key in ["name", "serviceName"] { if let name = host[key] as? String, labels[name] == nil { labels[name] = "host-\(count)" } }
                for endpoint in host["endpoints"] as? [String] ?? [] {
                    let address = String(endpoint.prefix { $0 != ":" })
                    if address.contains(where: \.isLetter), labels[address] == nil { labels[address] = "host-\(count)" }
                }
            }
            for name in live + names("infra.json", "machines") + names("delegation.json", "runs") where labels[name] == nil && name != "local" && !name.isEmpty {
                count += 1
                labels[name] = "host-\(count)"
            }
            return labels
        }

        // MARK: Time

        /// Runs `work` on a thread of its own and stops waiting for it after `seconds`: a file on a
        /// volume that went away blocks its reader for good, and nothing can interrupt that.
        private static func within<T>(_ seconds: TimeInterval, _ work: @escaping @Sendable () -> T) async -> T? {
            await withCheckedContinuation { (waiter: CheckedContinuation<T?, Never>) in
                let once = Once(waiter)
                DispatchQueue.global(qos: .userInitiated).async { once.settle(work()) }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { once.settle(nil) }
            }
        }

        private final class Once<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var waiter: CheckedContinuation<T?, Never>?
            init(_ waiter: CheckedContinuation<T?, Never>) { self.waiter = waiter }
            func settle(_ value: T?) {
                let waiter = lock.withLock { defer { self.waiter = nil }; return self.waiter }
                waiter?.resume(returning: value)
            }
        }
    }
}
