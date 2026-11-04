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
            try? Data(failure.utf8).write(to: compEditsDirectory.appendingPathComponent(job.staged.map { "\(job.visualID)-\($0).failed" }
                                                                                         ?? "\(job.visualID)-r\(job.revision).failed"), options: .atomic)
        }
        try? FileManager.default.removeItem(at: compEditsDirectory.appendingPathComponent(job.fileName))
    }

    /// Why the edit saved as `visualID` revision `revision` did not become a revision, if it failed.
    /// Why the staged edit `staged` did not become a revision, if it failed.
    public func compEditFailure(visualID: String, staged: String) -> String? {
        try? String(contentsOf: compEditsDirectory.appendingPathComponent("\(visualID)-\(staged).failed"), encoding: .utf8)
    }

    public func compEditFailure(visualID: String, revision: Int) -> String? {
        try? String(contentsOf: compEditsDirectory.appendingPathComponent("\(visualID)-r\(revision).failed"), encoding: .utf8)
    }
}

public enum CanvasCompRevision {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noParent(String), notCanvas(String), maker(CanvasCompError), write(String), taken(String)
        public var description: String {
            switch self {
            case .noParent(let s), .notCanvas(let s), .write(let s), .taken(let s): s
            case .maker(.appNotRunning): CanvasCompMaker.appAbsent
            case .maker(.canvasDisabled): CanvasCompMaker.disabled
            case .maker(.failed(let s)): s
            }
        }
    }

    /// Makes revision `revision` of `visualID` from the canvas checkpoint `<visualID>-r<revision>` the human saved, and
    /// puts it in the block where revision `revision - 1` was. Idempotent: this same edit already on disk is left alone,
    /// and an `r<revision>` someone else made (an agent's revision that took the number first) is a failure, never passed off
    /// as the edit.
    ///
    /// The draft is staged in `threads/comp-edits/<visualID>-r<n>.draft/`, outside `visuals/`: the app's canvas writes the
    /// export and snapshots there (`--out`), and only this runner moves the finished folder into `visuals/`.
    /// A queued edit made into its revision (wave 2, NEW-1): the number is the next free one under
    /// the visual's lock (`VisualDraft.nextFreeRevision`, which counts revisions, drafts, every job's
    /// reservation and every other queued edit), reserved on the job before anything runs, so an
    /// edit never takes a number a job holds and never needs the one after the shown revision. The
    /// canvas then retains the saved checkpoint under `<visual>-r<n>`, so the two agree. A rerun keeps
    /// its reservation, and finds its own revision only by the manifest naming this edit.
    public static func finalizeEdit(_ start: CanvasCompEditJob, intakeDirectory: URL, intake: UUID,
                                    maker: any CanvasCompMaking, madeOnCheckpoint: Int) async throws {
        guard let id = VisualID(rawValue: start.visualID) else { throw Failure.noParent("not a usable visual id") }
        let tapes = TapeStore(intakeDirectory: intakeDirectory)
        let store = DiskVisualStore(intakeDirectory: intakeDirectory)
        let threads = ThreadStore(intakeDirectory: intakeDirectory)
        var job = start
        let revision = try VisualLock.with(id, intakeDirectory: intakeDirectory) { () throws -> Int in
            if let reserved = job.reserved { return reserved }
            let next = VisualDraft.nextFreeRevision(id, in: intakeDirectory, excludingEdit: job.key)
            job.reserved = next
            try threads.queue(job)
            return next
        }
        if let made = store.revision(id, r: revision) {
            guard made.manifest.madeBy == .you, made.manifest.job == job.key else {
                throw Failure.taken("r\(revision) of \(job.visualID) is already taken by another edit")
            }
            return
        }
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

    public static func finalizeHumanEdit(intakeDirectory: URL, intake: UUID, visualID: String, revision: Int,
                                         maker: any CanvasCompMaking, madeOnCheckpoint: Int) async throws {
        guard let id = VisualID(rawValue: visualID), revision >= 2 else { throw Failure.noParent("not a usable visual id or revision") }
        let tapes = TapeStore(intakeDirectory: intakeDirectory)
        let store = DiskVisualStore(intakeDirectory: intakeDirectory)
        let folder = tapes.revisionDirectory(id, r: revision)
        if store.revision(id, r: revision) != nil {
            let ref = store.read(id, r: revision, name: CanvasCompFiles.ref, offset: 0, limit: 64 * 1024)
                .flatMap { try? JSONDecoder().decode(CanvasCompRef.self, from: $0.data) }
            guard let ref, ref.createdBy == "you", ref.checkpointID == CanvasCompFiles.checkpointID(visualID: visualID, revision: revision) else {
                throw Failure.taken("r\(revision) of \(visualID) is already taken by another edit")
            }
            return
        }
        guard let parent = store.revision(id, r: revision - 1) else { throw Failure.noParent("revision \(revision - 1) of \(visualID) is not on disk") }
        guard CanvasCompFiles.isCanvas(parent.manifest) else { throw Failure.notCanvas("\(visualID) r\(revision - 1) is not a canvas comp") }

        let threads = ThreadStore(intakeDirectory: intakeDirectory)
        let draft = threads.compEditsDirectory.appendingPathComponent("\(visualID)-r\(revision).draft", isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: draft)
        do {
            try IntakeDirectory.create(threads.compEditsDirectory, in: intakeDirectory)
            try fm.createDirectory(at: draft, withIntermediateDirectories: true)
            try Data(#"{"createdBy":"you"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
        } catch { throw Failure.write("couldn't make the draft: \(error)") }
        let result: CanvasCompResult
        do { result = try await maker.makeComp(intake: intake, visualID: visualID, revision: revision, draft: draft) }
        catch {
            // Every failure, a cancellation included, leaves no draft; the job's own fate is the runner's to decide.
            try? fm.removeItem(at: draft)
            if let error = error as? CanvasCompError { throw Failure.maker(error) }
            throw error
        }
        do {
            let p = parent.manifest
            let manifest = VisualManifest(provider: p.provider, providerVersion: p.providerVersion, kind: p.kind, title: p.title, entry: result.entry,
                                          states: result.states, sizes: result.sizes, pins: p.pins, madeOnCheckpoint: madeOnCheckpoint,
                                          madeBy: .you, parent: revision - 1, alternates: [], primary: p.primary, files: try files(in: draft))
            try write(manifest, to: draft.appendingPathComponent("manifest.json"))
            // Under the visual's lock, and never over a published revision (wave 2, A1-3/A1-4).
            try VisualLock.with(id, intakeDirectory: tapes.intakeDirectory) {
                guard !fm.fileExists(atPath: folder.path) else { throw RevisionPublished(id: id, r: revision) }
                try fm.moveItem(at: draft, to: folder)
                try replaceInBlock(tapes: tapes, id: id, old: revision - 1, new: revision)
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
