import CryptoKit
import Darwin
import Foundation

/// `visual.json`, the small file the agent writes beside its source (spec §9 step 3): the block's
/// title, an optional caption, and the states the visual shows (none for a diagram).
public struct VisualDraftInfo: Codable, Equatable, Sendable {
    public var title: String
    public var caption: String?
    public var states: [String]?
    public init(title: String, caption: String? = nil, states: [String]? = nil) {
        self.title = title; self.caption = caption; self.states = states
    }
}

/// A draft revision folder: `visuals/<id>/draft-<n>/`, where the agent writes and the generator
/// runs, renamed to `r<n>` once it passes validation (spec §9 steps 2–5). A draft is never read
/// by a renderer or the phone: `DiskVisualStore` lists only `r<n>` folders.
public enum VisualDraft {
    public static let infoName = "visual.json"

    /// The revision a new draft becomes: one past every revision and draft on disk, from 1.
    public static func nextRevision(_ id: VisualID, in intakeDirectory: URL) -> Int {
        let folder = TapeStore(intakeDirectory: intakeDirectory).visualsDirectory(id)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let used = names.compactMap { name -> Int? in
            if name.hasPrefix("draft-") { return Int(name.dropFirst(6)) }
            if name.first == "r" { return Int(name.dropFirst()) }
            return nil
        }
        return (used.max() ?? 0) + 1
    }

    /// Makes the draft folder for revision `r`, empty but for the kind's `assets`, replacing what
    /// an earlier attempt left. The assets are copied by content, never linked.
    public static func prepare(_ id: VisualID, r: Int, offer: VisualKindOffer, intakeDirectory: URL) throws -> URL {
        let draft = VisualJobStore(intakeDirectory: intakeDirectory).draftDirectory(id, r: r)
        let fm = FileManager.default
        if fm.fileExists(atPath: draft.path) { try fm.removeItem(at: draft) }
        try IntakeDirectory.create(draft, in: intakeDirectory)
        if let folder = offer.providerFolder {
            let root = URL(fileURLWithPath: folder, isDirectory: true)
            for asset in offer.assets {
                guard let parts = safeComponents(asset) else { continue }
                // Read now, without following a link: the catalogue checked the folder earlier,
                // and a `git pull` since could have swapped an asset for a link out of it (A1-11).
                guard let data = ConfinedFile.read(root: root.path, parts: parts, limit: VisualStoreLimits.maxFileBytes) else {
                    throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: asset])
                }
                let to = parts.reduce(draft) { $0.appendingPathComponent($1) }
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: to)
            }
        }
        return draft
    }

    /// The names Flight Deck writes into a revision, which an agent may not write (A1-6): a
    /// snapshot it drew itself would stand in for the one the app draws from the source.
    /// `pins.json` too (NEW-3): it is the one file of a final revision that changes, never listed.
    /// For a comp (`comp: true`) the canvas reference and the snapshots are the canvas's own output,
    /// written over anything the agent left (`VisualDraft.clearCanvasOutput`), so only the rest apply.
    static func isReserved(_ path: String, comp: Bool = false) -> Bool {
        let name = path.lowercased()
        if ["manifest.json", "block.json", "pins.json"].contains(name) { return true }
        guard !comp else { return false }
        return name == "canvas.ref.json" || (name.hasPrefix("snapshot@") && name.hasSuffix(".png") && !name.contains("/"))
    }

    /// Removes what only the canvas may write from a comp's draft before the canvas runs (NEW-3), so
    /// a canvas reference, a snapshot or an export the agent wrote can't pass for the canvas's.
    static func clearCanvasOutput(_ draft: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: draft.path)) ?? [] {
            let lower = name.lowercased()
            if lower == "canvas.ref.json" || lower == "export" || (lower.hasPrefix("snapshot@") && lower.hasSuffix(".png")) {
                try? fm.removeItem(at: draft.appendingPathComponent(name))
            }
        }
    }

    /// One past every revision, every draft, every revision a job holds and every number a saved comp
    /// edit holds (NEW-1): the one rule every writer of a new `r<n>` allocates by, under the
    /// visual's lock.
    public static func nextFreeRevision(_ id: VisualID, in intakeDirectory: URL, excludingJob job: String? = nil,
                                        excludingEdit edit: String? = nil) -> Int {
        let held = VisualJobStore(intakeDirectory: intakeDirectory).jobs(id).filter { $0.id != job }.compactMap(\.revision)
        let edits = ThreadStore(intakeDirectory: intakeDirectory).pendingCompEdits()
            .filter { $0.visualID == id.rawValue && $0.key != edit }
            .flatMap { [$0.reserved, $0.staged == nil ? $0.revision : nil].compactMap { $0 } }
        return max(nextRevision(id, in: intakeDirectory), (held + edits).max().map { $0 + 1 } ?? 1)
    }

    /// Bytes on disk under `draft`, and how many files: what a job checks while its agent writes
    /// (A1-14). Stops counting past the limits.
    static func usage(_ draft: URL) -> (bytes: Int64, files: Int) {
        var bytes: Int64 = 0, files = 0
        let walker = FileManager.default.enumerator(at: draft, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let url = walker?.nextObject() as? URL {
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
            bytes += Int64(v.fileSize ?? 0)
            files += 1
            if bytes > VisualDraftValidator.maxBytes || files > VisualDraftValidator.maxFiles { break }
        }
        return (bytes, files)
    }

    /// `/`-separated parts of a relative path, or nil when any part could leave its folder.
    static func safeComponents(_ path: String) -> [String]? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }) else { return nil }
        return parts
    }
}

/// What a draft that passed validation holds: everything the manifest needs.
public struct ValidatedDraft: Equatable, Sendable {
    public var info: VisualDraftInfo
    public var entry: String
    public var states: [String]
    public var sizes: [String]
    public var files: [VisualFileEntry]
}

/// Spec §9 step 5, within §18's limits: the entry file exists, the declared states exist, nothing
/// reaches an external URL, and the folder is at most 10 MB (64 files, each a plain file of at
/// least one byte, no links, no `.git`). Every problem is listed, as the agent's retry needs them
/// all at once.
public enum VisualDraftValidator {
    public static let maxBytes = Int64(VisualStoreLimits.maxFileBytes)
    public static let maxFiles = 64

    public static func validate(draft: URL, offer: VisualKindOffer, comp: CanvasCompResult? = nil)
        -> Result<ValidatedDraft, VisualProblems> {
        var problems: [String] = []
        let fm = FileManager.default

        var info: VisualDraftInfo?
        let infoURL = draft.appendingPathComponent(VisualDraft.infoName)
        if let data = try? Data(contentsOf: infoURL) {
            do { info = try JSONDecoder().decode(VisualDraftInfo.self, from: data) }
            catch { problems.append("visual.json is not {\"title\", \"caption\", \"states\"}: \(error)") }
        } else {
            problems.append("visual.json is missing; write {\"title\": …, \"caption\": …, \"states\": […]} beside the source.")
        }
        if let title = info?.title, title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            problems.append("visual.json has an empty title.")
        }

        // Every file, walked without following anything.
        var files: [(path: String, url: URL, size: Int64)] = []
        var total: Int64 = 0
        let walker = fm.enumerator(at: draft, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey,
                                                                           .isDirectoryKey, .fileSizeKey, .linkCountKey],
                                   options: [])
        while let url = walker?.nextObject() as? URL {
            let rel = String(url.standardizedFileURL.path.dropFirst(draft.standardizedFileURL.path.count + 1))
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey,
                                                           .fileSizeKey, .linkCountKey])
            if values?.isSymbolicLink == true { problems.append("\(rel) is a link; write plain files only."); continue }
            if values?.isDirectory == true {
                if url.lastPathComponent.lowercased() == ".git" { problems.append("\(rel) is a .git folder.") ; walker?.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true else { problems.append("\(rel) is not a plain file."); continue }
            if (values?.linkCount ?? 1) > 1 { problems.append("\(rel) has another hard link."); continue }
            let size = Int64(values?.fileSize ?? 0)
            if size <= 0 { problems.append("\(rel) is empty."); continue }
            if VisualDraft.safeComponents(rel) == nil { problems.append("\(rel) is not a usable file name."); continue }
            if VisualDraft.isReserved(rel, comp: comp != nil) { problems.append("\(rel) is a name Flight Deck writes; don't write it."); continue }
            total += size
            files.append((rel, url, size))
        }
        if total > maxBytes {
            problems.append("the folder holds \(total) bytes; a visual is at most \(maxBytes) bytes (10 MB).")
        }
        if files.count > maxFiles { problems.append("the folder holds \(files.count) files; a visual is at most \(maxFiles).") }

        let entry = comp?.entry ?? offer.entry
        guard let entryFile = files.first(where: { $0.path == entry }) else {
            problems.append("the entry file \(entry) is missing; write the visual's source there.")
            return .failure(VisualProblems(problems))
        }

        // The declared states: what visual.json names must be the kind's (when it lists any), and
        // a page or picture must have an element with each non-default state's id.
        let declared = info?.states ?? []
        let states = comp?.states ?? (declared.isEmpty ? offer.states : declared)
        for state in declared where !VisualSnapshotKey.isSafeName(state) {
            problems.append("state \"\(state)\" is not a usable name ([A-Za-z0-9._-]).")
        }
        if comp == nil, !offer.states.isEmpty {
            for state in declared where !offer.states.contains(state) {
                problems.append("state \"\(state)\" is not one \(offer.kind) declares (\(offer.states.joined(separator: ", "))).")
            }
        }
        if comp == nil, ["html", "svg"].contains(offer.output) {
            let text = (try? String(contentsOf: entryFile.url, encoding: .utf8)) ?? ""
            for state in declared where state != "default" && !text.contains("id=\"\(state)\"") && !text.contains("id='\(state)'") {
                problems.append("state \"\(state)\" is declared but \(entry) has no element with id=\"\(state)\".")
            }
        }

        // Every file that reads as text, whatever its name (A1-9): a page can load a script from a
        // file with no extension.
        for file in files {
            guard let text = textContent(file.url) else { continue }
            if let url = externalURL(in: text) { problems.append("\(file.path) reaches outside the visual: \(url)") }
            if (file.path as NSString).pathExtension.lowercased() == "svg", let why = svgActive(text) {
                problems.append("\(file.path) has \(why); a picture runs nothing and links nowhere.")
            }
        }

        guard problems.isEmpty, let info else { return .failure(VisualProblems(problems)) }
        let entries = files.filter { $0.path != "manifest.json" }.sorted { $0.path < $1.path }.compactMap { file -> VisualFileEntry? in
            guard let data = try? Data(contentsOf: file.url) else { return nil }
            return VisualFileEntry(path: file.path, size: Int64(data.count),
                                   sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        let sizes = comp?.sizes ?? (offer.sizes.isEmpty ? ["default"] : offer.sizes)
        return .success(ValidatedDraft(info: info, entry: entry, states: states, sizes: sizes, files: entries))
    }

    /// A file's text when it is text: no NUL in its first 8 KB and valid UTF-8. Binary files
    /// (PNGs) name nothing.
    static func textContent(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.prefix(8192).contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// What in an SVG would run or reach out if it were ever loaded as a document rather than an
    /// image (A1-9): script, an event handler, a foreign object, or an `href` that is not a
    /// fragment of the picture itself.
    static func svgActive(_ text: String) -> String? {
        let lowered = text.lowercased()
        if lowered.contains("<script") { return "<script" }
        if lowered.range(of: #"\son[a-z]+\s*="#, options: .regularExpression) != nil { return "an on… handler" }
        if lowered.contains("<foreignobject") { return "<foreignObject" }
        let pattern = #"href\s*=\s*["']([^"']*)["']"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(match.range(at: 1), in: text) else { continue }
                let value = String(text[r])
                if !value.hasPrefix("#") && !value.lowercased().hasPrefix("data:image/") { return "an href to \(value)" }
            }
        }
        return nil
    }

    /// The first reference to something outside the folder: an `http(s)`, `ftp`, `ws(s)` or `file`
    /// URL, a `data:` URL of anything but an image, or a protocol-relative `//host` (a dotted name,
    /// `localhost`, or any name with a port) in an attribute or `url()`. JavaScript's `\/` escape
    /// is read as `/` first. XML namespace declarations (`xmlns="http://www.w3.org/2000/svg"`)
    /// are names, not loads.
    static func externalURL(in raw: String) -> String? {
        let text = raw.replacingOccurrences(of: "\\/", with: "/")
        let lowered = text.lowercased()
        if let r = lowered.range(of: #"(?<![a-z0-9])data:(?!image/)[a-z]+/[a-z0-9.+-]+"#, options: .regularExpression) {
            return String(text[r])
        }
        let schemes = ["https://", "http://", "ftp://", "wss://", "ws://", "file:", "//"]
        var index = lowered.startIndex
        while index < lowered.endIndex {
            guard let hit = schemes.compactMap({ s in lowered.range(of: s, range: index..<lowered.endIndex).map { ($0, s) } })
                .min(by: { $0.0.lowerBound < $1.0.lowerBound }) else { return nil }
            let (range, scheme) = hit
            let before = lowered[..<range.lowerBound]
            let isNamespace = before.hasSuffix("xmlns=\"") || before.hasSuffix("xmlns='")
                || before.range(of: #"xmlns:[a-z0-9_-]+=["']$"#, options: .regularExpression) != nil
            if scheme == "//" {
                // Only a protocol-relative reference counts: right after a quote, `(` or `=`.
                // A `//` comment or the `//` inside an already-matched scheme is not one.
                let prior = before.last
                if prior == "\"" || prior == "'" || prior == "(" || prior == "=" {
                    let rest = lowered[range.upperBound...]
                    let host = rest.prefix { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
                    let afterHost = rest.dropFirst(host.count)
                    let port = afterHost.first == ":" ? afterHost.dropFirst().prefix(while: \.isNumber) : ""
                    if !host.isEmpty, host.contains(".") || host == "localhost" || !port.isEmpty {
                        return "//" + host + (port.isEmpty ? "" : ":" + port)
                    }
                }
            } else if !isNamespace {
                let end = text[range.lowerBound...].firstIndex { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == ")" || $0 == "<" }
                    ?? text.endIndex
                return String(text[range.lowerBound..<end].prefix(120))
            }
            index = range.upperBound
        }
        return nil
    }
}

/// A draft's problems, in the order found, as the agent's retry and the block read them.
public struct VisualProblems: Error, Equatable, Sendable {
    public var problems: [String]
    public init(_ problems: [String]) { self.problems = problems }
    public var summary: String { problems.joined(separator: " ") }
}

/// Spec §9 step 5's last half, and §7: the manifest is written into the draft, the draft becomes
/// the immutable `r<n>`, and `block.json` names it — the primary for a visual's first revision,
/// one more filmstrip entry (with its reason and maker) for an alternate. ThreadRunner only.
public enum VisualRevisionWriter {
    /// The draft becomes `r<r>`: its manifest written, the folder renamed, and the block naming it
    /// (the primary for a visual's first revision, else an alternate with its reason and maker).
    /// Under the visual's lock, so no other job's finalize or a Make primary loses this write
    /// (A1-4). Throws `RevisionPublished` when `r<r>` already exists: a published revision is
    /// never replaced (§7, A1-3).
    public static func finalize(_ validated: ValidatedDraft, draft: URL, id: VisualID, r: Int, offer: VisualKindOffer,
                                job: VisualJob, intakeDirectory: URL) throws {
        try VisualLock.with(id, intakeDirectory: intakeDirectory) {
            let tape = TapeStore(intakeDirectory: intakeDirectory)
            let final = tape.revisionDirectory(id, r: r)
            guard !FileManager.default.fileExists(atPath: final.path) else { throw RevisionPublished(id: id, r: r) }
            let existing = DiskVisualStore(intakeDirectory: intakeDirectory).blockState(id)
            let manifest = VisualManifest(
                provider: offer.providerID, providerVersion: offer.providerVersion, kind: offer.kind,
                title: validated.info.title, entry: validated.entry, states: validated.states, sizes: validated.sizes,
                pins: offer.pinScheme, madeOnCheckpoint: job.checkpoint, madeBy: job.by,
                parent: existing?.primary.r, alternates: [], primary: existing == nil, files: validated.files, job: job.id)
            try IntakeJSON.encoder.encode(manifest).write(to: draft.appendingPathComponent("manifest.json"), options: .atomic)
            try FileManager.default.moveItem(at: draft, to: final)
            try listLocked(id, r: r, kind: offer.kind, job: job, intakeDirectory: intakeDirectory)
        }
    }

    /// Finishes a publish a crash cut short (NEW-2): the draft already holds the job's manifest, so it
    /// becomes `r<r>` and the block names it, under the lock, never over a published revision.
    public static func publish(_ draft: URL, id: VisualID, r: Int, kind: String, job: VisualJob, intakeDirectory: URL) throws {
        try VisualLock.with(id, intakeDirectory: intakeDirectory) {
            let final = TapeStore(intakeDirectory: intakeDirectory).revisionDirectory(id, r: r)
            guard !FileManager.default.fileExists(atPath: final.path) else { throw RevisionPublished(id: id, r: r) }
            try FileManager.default.moveItem(at: draft, to: final)
            try listLocked(id, r: r, kind: kind, job: job, intakeDirectory: intakeDirectory)
        }
    }

    /// Makes sure the block names published revision `r` (a runner that died between the rename
    /// and the block write finishes the job this way, A2-6). Nothing else changes.
    public static func list(_ id: VisualID, r: Int, kind: String, job: VisualJob, intakeDirectory: URL) throws {
        try VisualLock.with(id, intakeDirectory: intakeDirectory) {
            try listLocked(id, r: r, kind: kind, job: job, intakeDirectory: intakeDirectory)
        }
    }

    private static func listLocked(_ id: VisualID, r: Int, kind: String, job: VisualJob, intakeDirectory: URL) throws {
        let ref = RevisionRef(visualID: id, r: r)
        let existing = DiskVisualStore(intakeDirectory: intakeDirectory).blockState(id)
        if existing?.representations.contains(ref) == true { return }
        var state = existing ?? BlockState(representations: [], primary: ref)
        state.representations.append(ref)
        if existing != nil {
            var alternates = state.alternates ?? []
            alternates.removeAll { $0.revision == r }
            alternates.append(VisualAlternate(revision: r, kind: kind, reason: job.reason, by: job.by))
            state.alternates = alternates
        }
        try write(state, id: id, intakeDirectory: intakeDirectory)
    }

    /// The human's "Make primary" (§8): `r` becomes the ★, the old primary stays in the
    /// filmstrip. Refused for a revision the block does not show. Under the visual's lock.
    @discardableResult
    public static func makePrimary(_ id: VisualID, r: Int, intakeDirectory: URL) throws -> Bool {
        try VisualLock.with(id, intakeDirectory: intakeDirectory) {
            let store = DiskVisualStore(intakeDirectory: intakeDirectory)
            guard var state = store.blockState(id), state.representations.contains(where: { $0.r == r }),
                  state.primary.r != r else { return false }
            let old = state.primary
            state.primary = RevisionRef(visualID: id, r: r)
            // The old primary is an alternate now; the new one is not.
            var alternates = state.alternates ?? []
            alternates.removeAll { $0.revision == r }
            if !alternates.contains(where: { $0.revision == old.r }), let kind = store.revision(id, r: old.r)?.manifest.kind {
                alternates.append(VisualAlternate(revision: old.r, kind: kind, reason: nil, by: .you))
            }
            state.alternates = alternates
            try write(state, id: id, intakeDirectory: intakeDirectory)
            return true
        }
    }

    static func write(_ state: BlockState, id: VisualID, intakeDirectory: URL) throws {
        let url = TapeStore(intakeDirectory: intakeDirectory).visualsDirectory(id).appendingPathComponent("block.json")
        try IntakeJSON.encoder.encode(state).write(to: url, options: .atomic)
    }
}

/// `finalize` found the revision already published.
public struct RevisionPublished: Error, Equatable, Sendable {
    public let id: VisualID
    public let r: Int
}

/// One visual's lock, `visuals/<id>/.lock` (a name no revision or draft can have): an exclusive
/// `flock` held while a revision number is chosen and its draft made, while a draft becomes
/// `r<n>`, and around every read-modify-write of `block.json` or a manifest (A1-4, A2-6). Each
/// holder opens its own descriptor, so two tasks in one process exclude each other as two
/// processes would. Held for file operations only, never across an agent run.
public enum VisualLock {
    public static func with<T>(_ id: VisualID, intakeDirectory: URL, _ body: () throws -> T) throws -> T {
        let folder = TapeStore(intakeDirectory: intakeDirectory).visualsDirectory(id)
        try IntakeDirectory.create(folder, in: intakeDirectory)
        let fd = open(folder.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 { guard errno == EINTR else { throw CocoaError(.fileLocking) } }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

/// Reads `root/<parts>` one component at a time with `O_NOFOLLOW` (A1-11): a provider file that
/// became a link after the catalogue checked the folder is refused, never followed. nil for a
/// link anywhere on the way, anything but a plain file, or more than `limit` bytes.
public enum ConfinedFile {
    public static func read(root: String, parts: [String], limit: Int) -> Data? {
        guard !parts.isEmpty else { return nil }
        var dir = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        for (i, part) in parts.enumerated() {
            let last = i == parts.count - 1
            let next = openat(dir, part, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (last ? 0 : O_DIRECTORY))
            close(dir)
            guard next >= 0 else { return nil }
            dir = next
        }
        defer { close(dir) }
        var st = stat()
        guard fstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(limit) else { return nil }
        let handle = FileHandle(fileDescriptor: dir, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
}
