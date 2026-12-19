import CryptoKit
import Foundation

/// Gathers one report into a private folder and zips it. It only prepares: it makes no network
/// call and never sends, so a collected report goes nowhere until the person presses Send.
///
/// Reading the system log takes seconds, and the sheet asks for a new bundle after every pause in
/// typing. So what does not depend on the words is gathered, redacted and kept on the first
/// `collect`, and each `collect` only adds `report.json` and the zip. One collector is one report:
/// `BugReportWiring` makes one for each sheet.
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
    /// What the archive is cut to, and the most it may take when what is never cut needs more.
    private let target, sizeLimit: Int
    private let now: @Sendable () -> Date
    private let snapshot: (BugReportDraft) -> BugReportSnapshot

    private struct Subject: Equatable { var session: UUID?; var intake: String? }
    /// Not a child of the `collect` that started it: that one is cancelled by the next key typed.
    private var gathering: (subject: Subject, task: Task<Gathered, Error>)?
    private var conversation: Task<Contents, Never>?
    /// What the last bundle's files held when they were written, to compare with the folder.
    private var written: (files: URL, contents: [String: Data])?
    /// What the person did to the files in the Finder, kept for every later bundle.
    private var changes: [String: Change] = [:]
    private enum Change: Sendable { case removed, edited(Data) }

    init(places: Places, log: any BugReportLogReading, identity: BugReportRedactor.Identity, target: Int = BugReportSize.target, sizeLimit: Int = BugReportSize.bundle,
         now: @escaping @Sendable () -> Date = { Date() }, snapshot: @escaping (BugReportDraft) -> BugReportSnapshot) {
        self.places = places; self.log = log; self.identity = identity; self.target = target; self.sizeLimit = sizeLimit; self.now = now; self.snapshot = snapshot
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

    func discard(_ bundle: BugReportBundle) {
        // Looked at before it goes: an edit of the text must not bring back a file they deleted.
        _ = wasChanged(bundle)
        BugReportFolder.remove(bundle)
    }

    func finish() {
        gathering?.task.cancel(); conversation?.cancel()
        gathering = nil; conversation = nil; written = nil; changes = [:]
    }

    func wasChanged(_ bundle: BugReportBundle) -> Bool {
        guard let written, written.files == bundle.directory else { return false }
        // The archive is what goes, so one that is gone or is another needs making again.
        var found = (try? Data(contentsOf: bundle.zip)).map(Self.digest) != bundle.sha256
        for (name, data) in written.contents {
            let now = try? Data(contentsOf: bundle.directory.appendingPathComponent(name))
            guard now != data else { continue }
            found = true
            // `report.json` is written anew each time, so an edited one can only be left out.
            changes[name] = name == "report.json" ? .removed : now.map(Change.edited) ?? .removed
        }
        return found
    }

    nonisolated private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    nonisolated static func prune(_ reports: URL, now: Date) { BugReportFolder.prune(reports, now: now) }

    func collect(_ draft: BugReportDraft) async throws -> BugReportBundle {
        let gathered = try await gather(draft)
        var contents = gathered.contents
        if draft.includesTranscript {
            let reading = conversation ?? Task.detached(priority: .userInitiated) { await Work.conversation(gathered) }
            conversation = reading
            contents.add(await reading.value)
        } else {
            contents.leftOut.append("transcript.jsonl: the conversation is not included, because you did not turn it on.")
            // Turning it on again is asking for it again.
            changes["transcript.jsonl"] = nil
        }
        try Task.checkCancellation()
        let reports = places.reports, target = min(target, sizeLimit), sizeLimit = sizeLimit, changes = changes
        let task = Task.detached(priority: .userInitiated) { [contents] in
            try await Work.assemble(draft, gathered, contents, changes: changes, target: target, sizeLimit: sizeLimit, reports: reports)
        }
        let (bundle, files): (BugReportBundle, [String: Data])
        do {
            (bundle, files) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch let error as BugReportError where error == Self.nothingLeft {
            // Kept, what they removed would make every later try end here too.
            finish()
            throw error
        }
        written = (bundle.directory, files)
        return bundle
    }

    nonisolated private static let nothingLeft = BugReportError.refused("You removed every file, so there is nothing to send. Try again gathers them anew.")

    private func gather(_ draft: BugReportDraft) async throws -> Gathered {
        let subject = Subject(session: draft.session, intake: draft.intake)
        if let gathering, gathering.subject == subject { return try await gathering.task.value }
        finish()
        // Memory is read here, in one go, so its facts are of one moment; the rest happens elsewhere.
        let work = Work(places: places, log: log, identity: identity, now: now(), snapshot: snapshot(draft), draft: draft)
        let task = Task.detached(priority: .userInitiated) { try await work.gather() }
        gathering = (subject, task)
        do { return try await task.value } catch {
            // Try again gathers again.
            if gathering?.task == task { gathering = nil }
            throw error
        }
    }

    /// Files, and what the report says about those that are short or missing.
    private struct Contents: Sendable {
        var items: [BugReportSources.Item] = [], trimmed: [String] = [], leftOut: [String] = []

        mutating func add(_ more: Contents) { items += more.items; trimmed += more.trimmed; leftOut += more.leftOut }

        mutating func cut(_ index: Int, to limit: Int) {
            let before = items[index].data.count
            guard before > limit else { return }
            let name = items[index].name
            if items[index].isLog {
                items[index].data = Self.newest(items[index].data, limit)
                if !items[index].why.hasSuffix(Self.newestOnly) { items[index].why += Self.newestOnly }
                trimmed.append("\(name): the oldest \((before - items[index].data.count) / 1000) KB were cut.")
            } else if name.hasSuffix(".md") {
                items[index].data = Data(String(decoding: items[index].data.prefix(limit), as: UTF8.self).utf8)
                items[index].why += Self.firstOnly
                trimmed.append("\(name): the last \((before - limit) / 1000) KB were cut.")
            } else {
                // Half a JSON file is no file.
                leftOut.append("\(name): it is too large (\(before / 1000) KB).")
                items[index].data = Data()
            }
        }

        /// What is cut first when the report does not fit: the longest and the least telling. The other
        /// logs come after these, but not the planning request's own: the report is about those.
        private static let cutFirst = ["transcript.jsonl", "app-log.jsonl", "crashes.json"]
        /// A log keeps this much of its newest end whatever happens: what went wrong is there.
        private static let least = 100_000

        /// Cuts from the oldest end until the archive fits in `budget`, and says whether it does. It may
        /// not: a plan is never cut for this, since half of one would mislead.
        mutating func fit(_ budget: Int) -> Bool {
            items.removeAll { $0.data.isEmpty }
            // Compressing takes time, and no file grows much by it.
            guard items.reduce(0, { $0 + $1.data.count + Self.entry($1) }) > budget else { return true }
            var sizes = items.map(Self.zipped), total = sizes.reduce(0, +)
            let first = Self.cutFirst.compactMap { name in items.firstIndex { $0.name == name } }
            let others = items.indices.filter { items[$0].isLog && !first.contains($0) && !items[$0].name.hasPrefix("intake") }.sorted { sizes[$0] > sizes[$1] }
            for index in first + others {
                let before = items[index].data.count
                var reports = 0
                while total > budget {
                    if items[index].isLog {
                        let share = Double(max(0, sizes[index] - (total - budget))) / Double(sizes[index])
                        let keep = max(Self.least, Int(Double(items[index].data.count) * share * 0.98))
                        let newest = Self.newest(items[index].data, keep)
                        guard newest.count < items[index].data.count, !newest.isEmpty else { break }
                        items[index].data = newest
                    } else {
                        guard let fewer = Self.withoutTheOldestReport(items[index].data) else { break }
                        items[index].data = fewer
                        reports += 1
                    }
                    let size = Self.zipped(items[index])
                    total += size - sizes[index]
                    sizes[index] = size
                }
                guard items[index].data.count < before else { continue }
                items[index].why += Self.newestOnly
                trimmed.append(reports > 0 ? "\(items[index].name): the oldest \(reports) reports were left out."
                                           : "\(items[index].name): the oldest \((before - items[index].data.count) / 1000) KB were cut.")
            }
            return total <= budget
        }

        /// The file that takes the most of the archive.
        var largest: String? { items.max { Self.zipped($0) < Self.zipped($1) }?.name }

        /// Said in the list of files, where the person decides.
        static let newestOnly = " Newest part only.", firstOnly = " First part only."

        /// About what `item` takes in the archive: `ditto` compresses each file by itself, the same way.
        private static func zipped(_ item: BugReportSources.Item) -> Int {
            ((try? (item.data as NSData).compressed(using: .zlib).length) ?? item.data.count) + entry(item)
        }
        /// What names a file in the archive, twice, with its dates and sizes.
        private static func entry(_ item: BugReportSources.Item) -> Int { 2 * item.name.utf8.count + 250 }

        /// `crashes.json` has its newest report first.
        private static func withoutTheOldestReport(_ data: Data) -> Data? {
            guard var crashes = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let reports = crashes["reports"] as? [Any], reports.count > 1 else { return nil }
            crashes["reports"] = Array(reports.dropLast())
            return BugReportRedactor.encode(crashes, pretty: true)
        }

        /// Redaction is the last thing done to a file. After it, lines are only removed. The files go
        /// side by side, since the time for it is one limit for all of them together.
        mutating func finish(_ redactor: BugReportRedactor) {
            for index in items.indices { items[index].name = BugReportFolder.entryName(items[index].name) }
            let deadline = Date() + BugReportRedactor.patience, whole = items, done = Redacted()
            DispatchQueue.concurrentPerform(iterations: whole.count) { index in
                done.set(index, redactor.redacted(whole[index].data, named: whole[index].name, until: deadline))
            }
            for index in items.indices {
                // A file with no result is one nothing looked at, so it does not go.
                items[index].data = done.files[index]?.data ?? Data()
                if let note = done.files[index]?.note {
                    trimmed.append(note)
                    if !items[index].data.isEmpty { items[index].why += items[index].isLog ? Self.newestOnly : Self.firstOnly }
                }
                cut(index, to: items[index].limit)
            }
            items.removeAll { $0.data.isEmpty }
        }

        private final class Redacted: @unchecked Sendable {
            private let lock = NSLock()
            private var _files: [Int: (data: Data, note: String?)] = [:]
            var files: [Int: (data: Data, note: String?)] { lock.withLock { _files } }
            func set(_ index: Int, _ file: (data: Data, note: String?)) { lock.withLock { _files[index] = file } }
        }

        private static func newest(_ data: Data, _ limit: Int) -> Data {
            guard data.count > limit else { return data }
            let tail = data.suffix(limit)
            guard let end = tail.firstIndex(of: 0x0A) else { return Data() }
            return Data(tail[tail.index(after: end)...])
        }
    }

    /// Everything but the person's words and the conversation, ready to be written.
    private struct Gathered: Sendable {
        var contents: Contents
        let sources: BugReportSources, redactor: BugReportRedactor, at: Date
    }

    /// What happens off the main actor.
    private struct Work: Sendable {
        let places: Places, log: any BugReportLogReading, identity: BugReportRedactor.Identity, now: Date
        let snapshot: BugReportSnapshot, draft: BugReportDraft

        typealias Item = BugReportSources.Item
        /// What one source may take before the report goes on without it.
        static let patience: TimeInterval = 15

        func gather() async throws -> Gathered {
            BugReportFolder.prune(places.reports, now: now)
            let places = places, snapshot = snapshot, draft = draft, now = now, identity = identity
            // The slowest by far, so it runs beside all the others.
            async let logged = log.read()
            // Without the labels nothing could be collected safely, so this one is not optional.
            guard let prepared = await Self.within(Self.patience, { () -> (BugReportSources, BugReportRedactor) in
                (BugReportSources(places: places, snapshot: snapshot, draft: draft, now: now), BugReportRedactor(.gathered(identity, state: places.state, snapshot: snapshot)))
            }) else { throw BugReportError.nothingToCollect }
            let (sources, redactor) = prepared

            var contents = Contents()
            func add(_ name: String, _ source: @escaping @Sendable () throws -> Item) async { contents.add(await Self.read(name, source)) }

            await add("live-state.json") {
                guard !snapshot.live.isEmpty else { throw BugReportSources.Missing(why: "the app's state could not be read") }
                return Item(name: "live-state.json", why: "What Flight Deck has in memory right now: each tab's status and what it waits for, accounts by number, and settings. No titles and no messages.",
                            data: BugReportLiveState.completed(snapshot))
            }
            if draft.intake != nil {
                await add("intake.json") { try sources.intakeRecord() }
                if sources.intakeID != nil {
                    await add("intake-rounds.json") { try sources.rounds() }
                    await add("intake-runs.json") { try sources.seats() }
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

            let (lines, notes) = await logged
            try Task.checkCancellation()
            contents.trimmed += notes
            if var (item, note) = BugReportSources.log(lines) {
                if note != nil { item.why += Contents.newestOnly }
                contents.items.append(item)
                contents.trimmed += [note].compactMap { $0 }
            } else { contents.leftOut.append("app-log.jsonl: the system log has no lines from Flight Deck.") }
            guard !contents.items.isEmpty else { throw BugReportError.nothingToCollect }
            contents.finish(redactor)
            return Gathered(contents: contents, sources: sources, redactor: redactor, at: now)
        }

        static func conversation(_ gathered: Gathered) async -> Contents {
            let sources = gathered.sources
            var contents = await read("transcript.jsonl") { try sources.transcript() }
            contents.finish(gathered.redactor)
            return contents
        }

        private static func read(_ name: String, _ source: @escaping @Sendable () throws -> Item) async -> Contents {
            switch await within(patience, { () -> Result<Item, Error> in Result { try source() } }) {
            case .success(let item)?: Contents(items: [item])
            case .failure(let error as BugReportSources.Missing)?: Contents(leftOut: ["\(name): \(error.why)."])
            case .failure(let error)?: Contents(leftOut: ["\(name): \(error.localizedDescription)"])
            case nil: Contents(leftOut: ["\(name): reading it took too long."])
            }
        }

        // MARK: The bundle

        static func assemble(_ draft: BugReportDraft, _ gathered: Gathered, _ contents: Contents, changes: [String: Change], target: Int, sizeLimit: Int,
                             reports: URL) async throws -> (BugReportBundle, [String: Data]) {
            var contents = contents
            for (name, change) in changes.sorted(by: { $0.key < $1.key }) {
                guard let index = contents.items.firstIndex(where: { $0.name == name }) else { continue }
                switch change {
                case .removed:
                    contents.items.remove(at: index)
                    contents.leftOut.append("\(name): the person removed it.")
                case .edited(let data):
                    // Redacted too: what they typed in may name something they did not think of.
                    contents.items[index].data = gathered.redactor.file(data, named: name)
                    contents.trimmed.append("\(name): the person edited it.")
                }
            }
            let title = gathered.redactor.text(draft.title), description = gathered.redactor.text(draft.description)
            let hasReport = if case .removed? = changes["report.json"] { false } else { true }
            let whole = contents
            var budget = target - min(20_000, target / 4) // kept for report.json
            for attempt in 0... {
                contents = whole
                let fits = contents.fit(budget), largest = contents.largest
                if hasReport { contents.items.insert(reportItem(draft, contents, gathered, title: title, description: description), at: 0) }
                guard !contents.items.isEmpty else { throw BugReportCollector.nothingLeft }
                var bundle = try await write(contents.items, in: reports)
                let size = BugReportSources.size(bundle.zip) ?? 0
                // The sizes above are near and not exact, so the archive itself has the last word.
                if size > target, fits, attempt < 3 {
                    BugReportFolder.remove(bundle)
                    budget -= size - target + 2_000
                    continue
                }
                if size > sizeLimit { bundle.oversized = largest }
                bundle.title = title; bundle.description = description
                return (bundle, Dictionary(uniqueKeysWithValues: contents.items.map { ($0.name, $0.data) }))
            }
            throw BugReportCollector.nothingLeft
        }

        private static func reportItem(_ draft: BugReportDraft, _ contents: Contents, _ gathered: Gathered, title: String, description: String) -> Item {
            let cut = gathered.redactor.file(BugReportRedactor.encode(report(draft, contents, at: gathered.at), pretty: true), named: "report.json")
            var object = (try? JSONSerialization.jsonObject(with: cut)) as? [String: Any] ?? [:]
            // After the redaction: the words are the very ones shown, and the id, made here for
            // this bundle, is the one the server has it under.
            object["draft"] = (object["draft"] as? [String: Any] ?? [:]).merging(["id": draft.id.uuidString.lowercased(), "title": title, "description": description]) { $1 }
            return Item(name: "report.json", why: "Your words, the versions of Flight Deck and macOS, this Mac's model, processors and memory, and a list of what this report holds and what was left out.", data: BugReportRedactor.encode(object, pretty: true))
        }

        private static func report(_ draft: BugReportDraft, _ contents: Contents, at: Date) -> [String: Any] {
            var about: [String: Any] = [
                "kind": draft.kind.rawValue, "area": draft.area.rawValue, "includesTranscript": draft.includesTranscript,
                // The address itself travels in the request, where it is needed, and not in here.
                "contactGiven": draft.contact?.isEmpty == false,
            ]
            about["tab"] = draft.session?.uuidString
            about["intake"] = draft.intake
            let app = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(BugReportApp.current))) ?? [:]
            return [
                "v": 1, "collectedAt": BugReportSources.stamp(at), "app": app, "draft": about,
                "files": contents.items.map { ["name": $0.name, "bytes": $0.data.count, "why": $0.why] as [String: Any] },
                "trimmed": contents.trimmed, "leftOut": contents.leftOut,
                "redaction": "In what Flight Deck wrote, all but its own sentences and known values were replaced. What agents printed and people wrote, titles of tasks and tabs among it, was only counted, except for errors known beforehand, your title and description, and the plan, the planning notes and the conversation if this report has them. Secrets, environment values, names, e-mail addresses, addresses of machines and file paths were replaced where Flight Deck recognized them. Other projects, accounts and machines appear as project-2, account-1, host-1 and so on; project-1 is the one this report is about.",
            ]
        }

        /// The files in which people's and agents' own words stay (`BugReportShape`, `.prose`), by what
        /// the sheet calls them.
        static let quoted = ["intake-plan.md": "the plan", "intake-rounds.json": "the planning notes", "transcript.jsonl": "the conversation"]

        private static func write(_ items: [Item], in reports: URL) async throws -> BugReportBundle {
            let folder = try BugReportFolder.make(in: reports)
            let bundle = { (sha: String) in
                BugReportBundle(directory: folder.files, files: items.map { BugReportFile(name: $0.name, bytes: $0.data.count, why: $0.why, quotes: Self.quoted[$0.name]) },
                                zip: folder.zip, sha256: sha)
            }
            do {
                for item in items { try item.data.write(to: folder.files.appendingPathComponent(item.name)) }
                // Without resource forks or extended attributes, which can carry where a file came from.
                let zipped = await BugReportProcess.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", "--noacl", folder.files.path, folder.zip.path], seconds: 60)
                try Task.checkCancellation()
                guard zipped.status == 0 else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.zip.path)
                return bundle(BugReportCollector.digest(try Data(contentsOf: folder.zip)))
            } catch {
                BugReportFolder.remove(bundle(""))
                throw error
            }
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
