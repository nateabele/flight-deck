import Foundation
import CryptoKit

// What ThreadRunner, the one writer of `visuals/`, does with a comp's canvas side (spec §8, P2b):
//   - a human's restricted edit, saved by the app as canvas checkpoint `<visualID>-r<n>`, becomes revision `r<n>`: its
//     export and snapshots are made through `CanvasCompMaking`, its manifest says the human made it, and it takes the
//     place in the block of the revision it was made from, so later turns and rounds see it as a human edit;
//   - the pins the app reads from the canvas are written to `r<n>/pins.json`.

/// One saved edit waiting to become a revision: `threads/comp-edits/<visualID>-r<n>.json`. Written by the fold of
/// `ThreadCommand.compEdited`, removed when the revision lands or fails, so a runner that dies mid-job runs it again.
public struct CanvasCompEditJob: Codable, Equatable, Sendable {
    public var visualID: String
    /// With `staged`, the revision the edit was made from; without it (a job written before), the
    /// number the app chose.
    public var revision: Int
    /// The staging checkpoint the app saved the edit under (wave 2, NEW-1); nil before.
    public var staged: String?
    /// The revision ThreadRunner gave the edit, under the visual's lock, before anything else ran:
    /// a rerun keeps it, and no job or other edit takes it meanwhile.
    public var reserved: Int?
    public init(visualID: String, revision: Int, staged: String? = nil, reserved: Int? = nil) {
        self.visualID = visualID; self.revision = revision; self.staged = staged; self.reserved = reserved
    }
    /// Names the edit: its staging checkpoint, else `<visual>-r<n>`.
    public var key: String { staged ?? "\(visualID)-r\(revision)" }
    var fileName: String { staged.map { "\(visualID)-\($0).json" } ?? "\(visualID)-r\(revision).json" }
    var failedName: String { staged.map { "\(visualID)-\($0).failed" } ?? "\(visualID)-r\(revision).failed" }
    /// The revision the edit was made from.
    public var parent: Int { staged == nil ? revision - 1 : revision }
    /// The canvas checkpoint the app saved.
    public var source: String { staged ?? CanvasCompFiles.checkpointID(visualID: visualID, revision: revision) }
}

/// Why an edit did not become a revision: `threads/comp-edits/<visualID>-r<n>.failed`, the reason as text.
extension ThreadStore {
    public var compEditsDirectory: URL { threadsDirectory.appendingPathComponent("comp-edits", isDirectory: true) }

    public func pendingCompEdits() -> [CanvasCompEditJob] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: compEditsDirectory.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().compactMap {
            (try? Data(contentsOf: compEditsDirectory.appendingPathComponent($0))).flatMap { try? JSONDecoder().decode(CanvasCompEditJob.self, from: $0) }
        }
    }

    func queue(_ job: CanvasCompEditJob) throws {
        try IntakeDirectory.create(compEditsDirectory, in: intakeDirectory)
        try JSONEncoder().encode(job).write(to: compEditsDirectory.appendingPathComponent(job.fileName), options: .atomic)
    }

    func finish(_ job: CanvasCompEditJob, failure: String?) {
        if let failure {
            try? Data(failure.utf8).write(to: compEditsDirectory.appendingPathComponent(job.failedName), options: .atomic)
        } else {
            clearFailure(job)
        }
        try? FileManager.default.removeItem(at: compEditsDirectory.appendingPathComponent(job.fileName))
    }

    /// Why the staged edit `staged` did not become a revision, if it failed.
    public func compEditFailure(visualID: String, staged: String) -> String? {
        try? String(contentsOf: compEditsDirectory.appendingPathComponent("\(visualID)-\(staged).failed"), encoding: .utf8)
    }

    /// The staged edits of `visualID` that did not become a revision, oldest name first: each with
    /// its reason and the revision it was made from, so the block can offer it again (R2-6).
    public func failedCompEdits(visualID: String) -> [FailedCompEdit] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: compEditsDirectory.path)) ?? []
        return names.sorted().compactMap { name -> FailedCompEdit? in
            guard name.hasPrefix("\(visualID)-"), name.hasSuffix(".failed") else { return nil }
            let staged = String(name.dropFirst(visualID.count + 1).dropLast(".failed".count))
            guard let parent = CanvasCompFiles.stagingParent(staged, visualID: visualID),
                  let reason = compEditFailure(visualID: visualID, staged: staged) else { return nil }
            return FailedCompEdit(staged: staged, parent: parent, reason: reason)
        }
    }

    /// When `job` was last recorded as failed, if it is: a watcher tells a new failure from an old one.
    public func compEditFailedAt(_ job: CanvasCompEditJob) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: compEditsDirectory.appendingPathComponent(job.failedName).path))?[.modificationDate] as? Date
    }

    /// An edit sent again (Try again) is pending, not failed.
    func clearFailure(_ job: CanvasCompEditJob) {
        try? FileManager.default.removeItem(at: compEditsDirectory.appendingPathComponent(job.failedName))
    }

    /// Why the edit saved as `visualID` revision `revision` (before staging) did not become a revision, if it failed.
    public func compEditFailure(visualID: String, revision: Int) -> String? {
        try? String(contentsOf: compEditsDirectory.appendingPathComponent("\(visualID)-r\(revision).failed"), encoding: .utf8)
    }
}

public struct FailedCompEdit: Equatable, Sendable {
    public var staged: String
    public var parent: Int
    public var reason: String
}

public enum CanvasCompRevision {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noParent(String), notCanvas(String), maker(CanvasCompError), write(String), taken(String)
        public var description: String {
            switch self {
            case .noParent(let s), .notCanvas(let s), .write(let s), .taken(let s): s
            case .maker(.appNotRunning): CanvasCompMaker.appAbsent
            case .maker(.canvasDisabled): CanvasCompMaker.disabled
            case .maker(.failed(let s)), .maker(.taken(let s)): s
            }
        }
    }

    /// A queued edit made into its revision (wave 2, NEW-1). The number is the next free one under
    /// the visual's lock (`VisualDraft.nextFreeRevision`, which counts revisions, drafts, every job's
    /// reservation and every other queued edit), reserved on the job before anything runs, so an
    /// edit never takes a number a job holds and never needs the one after the shown revision. The
    /// canvas then retains the saved checkpoint under `<visual>-r<n>`, so the two agree.
    ///
    /// A rerun keeps its reservation, and finds its own revision only by the manifest naming this
    /// edit; one it finds published but not in the block goes in the block (R2-4). A number someone
    /// else holds, on disk or in the canvas (an earlier edit that failed after the canvas kept it), is
    /// taken: the edit takes the next one (R2-1).
    ///
    /// The draft is staged in `threads/comp-edits/<visualID>-r<n>.draft/`, outside `visuals/`: the app's
    /// canvas writes the export and snapshots there (`--out`), and only this runner moves the finished
    /// folder into `visuals/`.
    public static func finalizeEdit(_ start: CanvasCompEditJob, intakeDirectory: URL, intake: UUID,
                                    maker: any CanvasCompMaking, madeOnCheckpoint: Int) async throws {
        guard let id = VisualID(rawValue: start.visualID) else { throw Failure.noParent("not a usable visual id") }
        let tapes = TapeStore(intakeDirectory: intakeDirectory)
        let store = DiskVisualStore(intakeDirectory: intakeDirectory)
        let threads = ThreadStore(intakeDirectory: intakeDirectory)
        var job = start
        /// The number to try: the reservation, else this edit's own published revision, else the next free one
        /// (and past `taken`, a number found held). Written on the job before anything else runs.
        func reserve(past taken: Int? = nil) throws -> Int {
            try VisualLock.with(id, intakeDirectory: intakeDirectory) { () throws -> Int in
                if taken == nil, let reserved = job.reserved { return reserved }
                let mine = taken == nil ? store.revisions(id).first { store.revision(id, r: $0)?.manifest.job == job.key } : nil
                let next = mine ?? max(VisualDraft.nextFreeRevision(id, in: intakeDirectory, excludingEdit: job.key), (taken ?? 0) + 1)
                job.reserved = next
                try threads.queue(job)
                return next
            }
        }
        var revision = try reserve()
        let first = revision
        for hop in 1...TurnContext.keepHops {
            if let made = store.revision(id, r: revision) {
                guard made.manifest.madeBy == .you, made.manifest.job == job.key else { revision = try reserve(past: revision); continue }
                try VisualLock.with(id, intakeDirectory: intakeDirectory) {
                    if store.blockState(id)?.representations.contains(RevisionRef(visualID: id, r: revision)) != true {
                        try replaceInBlock(tapes: tapes, id: id, old: job.parent, new: revision)
                    }
                }
                return
            }
            do { return try await make(job, revision: revision, id: id, tapes: tapes, store: store, threads: threads, intake: intake,
                                       maker: maker, madeOnCheckpoint: madeOnCheckpoint) }
            catch Failure.maker(.taken) {
                guard hop < TurnContext.keepHops else { throw Failure.taken(TurnContext.heldMessage(job.visualID, first: first, last: revision)) }
                revision = try reserve(past: revision)
            }
        }
        throw Failure.taken(TurnContext.heldMessage(job.visualID, first: first, last: revision))
    }

    private static func make(_ job: CanvasCompEditJob, revision: Int, id: VisualID, tapes: TapeStore, store: DiskVisualStore, threads: ThreadStore,
                             intake: UUID, maker: any CanvasCompMaking, madeOnCheckpoint: Int) async throws {
        let intakeDirectory = tapes.intakeDirectory
        guard let parent = store.revision(id, r: job.parent) else { throw Failure.noParent("revision \(job.parent) of \(job.visualID) is not on disk") }
        guard CanvasCompFiles.isCanvas(parent.manifest) else { throw Failure.notCanvas("\(job.visualID) r\(job.parent) is not a canvas comp") }
        let target = CanvasCompFiles.checkpointID(visualID: job.visualID, revision: revision)
        let fm = FileManager.default
        let draft = threads.compEditsDirectory.appendingPathComponent("\(job.visualID)-r\(revision).draft", isDirectory: true)
        try? fm.removeItem(at: draft)
        do {
            try IntakeDirectory.create(threads.compEditsDirectory, in: intakeDirectory)
            try fm.createDirectory(at: draft, withIntermediateDirectories: true)
            var info: [String: String] = ["createdBy": "you"]
            if job.source != target { info["from"] = job.source }
            try JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]).write(to: draft.appendingPathComponent("visual.json"))
        } catch { throw Failure.write("couldn't make the draft: \(error)") }
        let result: CanvasCompResult
        do { result = try await maker.makeComp(intake: intake, visualID: job.visualID, revision: revision, draft: draft) }
        catch {
            // Every failure, a cancellation included, leaves no draft; the job's own fate is the runner's to decide.
            try? fm.removeItem(at: draft)
            if let error = error as? CanvasCompError { throw Failure.maker(error) }
            throw error
        }
        let folder = tapes.revisionDirectory(id, r: revision)
        do {
            let p = parent.manifest
            let manifest = VisualManifest(provider: p.provider, providerVersion: p.providerVersion, kind: p.kind, title: p.title, entry: result.entry,
                                          states: result.states, sizes: result.sizes, pins: p.pins, madeOnCheckpoint: madeOnCheckpoint,
                                          madeBy: .you, parent: job.parent, alternates: [], primary: p.primary, files: try files(in: draft),
                                          job: job.key)
            try write(manifest, to: draft.appendingPathComponent("manifest.json"))
            try VisualLock.with(id, intakeDirectory: intakeDirectory) {
                guard !fm.fileExists(atPath: folder.path) else { throw RevisionPublished(id: id, r: revision) }
                try fm.moveItem(at: draft, to: folder)
                try replaceInBlock(tapes: tapes, id: id, old: job.parent, new: revision)
            }
        } catch { try? fm.removeItem(at: draft); throw Failure.write("couldn't store r\(revision): \(error)") }
    }

    /// `pins.json` of revision `revision`, when that revision is on disk.
    public static func writePins(_ pins: [VisualPin], intakeDirectory: URL, visualID: String, revision: Int) throws {
        guard let id = VisualID(rawValue: visualID), DiskVisualStore(intakeDirectory: intakeDirectory).revision(id, r: revision) != nil else { return }
        let url = TapeStore(intakeDirectory: intakeDirectory).revisionDirectory(id, r: revision).appendingPathComponent(CanvasCompFiles.pins)
        try write(VisualPins(pins: pins.filter { $0.revision == revision }), to: url)
    }

    /// Every regular file of the draft, as the manifest lists them.
    public static func files(in folder: URL) throws -> [VisualFileEntry] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return [] }
        var out: [VisualFileEntry] = []
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let path = String(url.standardizedFileURL.resolvingSymlinksInPath().path.dropFirst(base.count))
            guard path != "manifest.json" else { continue }
            let data = try Data(contentsOf: url)
            out.append(VisualFileEntry(path: path, size: Int64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()))
        }
        return out.sorted { $0.path < $1.path }
    }

    static func replaceInBlock(tapes: TapeStore, id: VisualID, old: Int, new: Int) throws {
        let url = tapes.visualsDirectory(id).appendingPathComponent("block.json")
        let oldRef = RevisionRef(visualID: id, r: old), newRef = RevisionRef(visualID: id, r: new)
        var state = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(BlockState.self, from: $0) }
            ?? BlockState(representations: [oldRef], primary: oldRef)
        if let i = state.representations.firstIndex(of: oldRef) { state.representations[i] = newRef } else { state.representations.append(newRef) }
        if state.primary == oldRef { state.primary = newRef }
        // An edited alternate stays an alternate, under its new number and with its reason.
        if var alternates = state.alternates, let i = alternates.firstIndex(where: { $0.revision == old }) {
            alternates[i].revision = new
            state.alternates = alternates
        }
        try write(state, to: url)
    }

    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
