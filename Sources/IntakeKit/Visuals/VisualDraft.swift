import CryptoKit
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
                let from = parts.reduce(root) { $0.appendingPathComponent($1) }
                let to = parts.reduce(draft) { $0.appendingPathComponent($1) }
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contentsOf: from).write(to: to)
            }
        }
        return draft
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
    /// Text the URL scan reads; a PNG's bytes are not a reference to anything.
    static let textExtensions: Set<String> = ["mmd", "svg", "html", "htm", "css", "js", "mjs", "json", "md", "txt", "xml",
                                               "ndjson", "jsonl", "csv"]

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

        for file in files where textExtensions.contains((file.path as NSString).pathExtension.lowercased()) {
            guard let text = try? String(contentsOf: file.url, encoding: .utf8) else { continue }
            if let url = externalURL(in: text) { problems.append("\(file.path) reaches outside the visual: \(url)") }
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

    /// The first reference to something outside the folder: an `http(s)`, `ftp`, `ws(s)`, `file`
    /// or `data:text/html` URL, or a protocol-relative `//host` in an attribute or `url()`. XML
    /// namespace declarations (`xmlns="http://www.w3.org/2000/svg"`) are names, not loads.
    static func externalURL(in text: String) -> String? {
        let lowered = text.lowercased()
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
                    let host = lowered[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
                    if host.contains(".") { return "//" + host }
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
    public static func finalize(_ validated: ValidatedDraft, draft: URL, id: VisualID, r: Int, offer: VisualKindOffer,
                                job: VisualJob, intakeDirectory: URL) throws {
        let tape = TapeStore(intakeDirectory: intakeDirectory)
        let store = DiskVisualStore(intakeDirectory: intakeDirectory)
        let existing = store.blockState(id)
        let isPrimary = existing == nil
        let manifest = VisualManifest(
            provider: offer.providerID, providerVersion: offer.providerVersion, kind: offer.kind,
            title: validated.info.title, entry: validated.entry, states: validated.states, sizes: validated.sizes,
            pins: offer.pinScheme, madeOnCheckpoint: job.checkpoint, madeBy: job.by,
            parent: existing?.primary.r, alternates: [], primary: isPrimary, files: validated.files)
        try IntakeJSON.encoder.encode(manifest).write(to: draft.appendingPathComponent("manifest.json"), options: .atomic)
        let final = tape.revisionDirectory(id, r: r)
        if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
        try FileManager.default.moveItem(at: draft, to: final)

        let ref = RevisionRef(visualID: id, r: r)
        var state = existing ?? BlockState(representations: [], primary: ref)
        if !state.representations.contains(ref) { state.representations.append(ref) }
        if !isPrimary {
            var alternates = state.alternates ?? []
            alternates.removeAll { $0.revision == r }
            alternates.append(VisualAlternate(revision: r, kind: offer.kind, reason: job.reason, by: job.by))
            state.alternates = alternates
        }
        try write(state, id: id, intakeDirectory: intakeDirectory)
    }

    /// The human's "Make primary" (§8): `r` becomes the ★, the old primary stays in the
    /// filmstrip. Refused for a revision the block does not show.
    @discardableResult
    public static func makePrimary(_ id: VisualID, r: Int, intakeDirectory: URL) throws -> Bool {
        guard var state = DiskVisualStore(intakeDirectory: intakeDirectory).blockState(id),
              state.representations.contains(where: { $0.r == r }), state.primary.r != r else { return false }
        let old = state.primary
        state.primary = RevisionRef(visualID: id, r: r)
        // The old primary is an alternate now; the new one is not.
        var alternates = state.alternates ?? []
        alternates.removeAll { $0.revision == r }
        if !alternates.contains(where: { $0.revision == old.r }),
           let kind = DiskVisualStore(intakeDirectory: intakeDirectory).revision(id, r: old.r)?.manifest.kind {
            alternates.append(VisualAlternate(revision: old.r, kind: kind, reason: nil, by: .you))
        }
        state.alternates = alternates
        try write(state, id: id, intakeDirectory: intakeDirectory)
        return true
    }

    static func write(_ state: BlockState, id: VisualID, intakeDirectory: URL) throws {
        let url = TapeStore(intakeDirectory: intakeDirectory).visualsDirectory(id).appendingPathComponent("block.json")
        try IntakeJSON.encoder.encode(state).write(to: url, options: .atomic)
    }
}
