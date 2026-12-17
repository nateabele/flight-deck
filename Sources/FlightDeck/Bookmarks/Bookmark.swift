import FleetKit
import Foundation

/// One bookmarked document, as `bookmarks.json` keeps it.
struct Bookmark: Codable, Equatable, Identifiable {
    struct File: Codable, Equatable {
        /// Where the agent wrote it.
        var path: String
        /// The same file in the main checkout, where it lands when a worktree is merged.
        var mainPath: String
        /// When the kept copy's source was last changed, so an unchanged file is not copied again.
        var copied: Date?
        /// The file's change date when a reply last named it. Apart from `copied`, which an hourly
        /// sweep moves on: a report edited and copied before its reply must still count as new.
        var announced: Date?
    }
    let id: UUID
    var key: String
    var title: String
    var files: [File]
    var projectPath: String
    var conversationID: String
    var sessionTitle: String
    var producedAt: Date
    var openedAt: Date?
    var isNew: Bool
    var isKept: Bool

    func expires(after days: Int?) -> Date? {
        guard !isKept, let days else { return nil }
        return max(openedAt ?? producedAt, producedAt).addingTimeInterval(Double(days) * 86_400)
    }
}

/// The conversation a hand-added bookmark came from.
struct BookmarkSource: Equatable {
    let conversationID: String
    let title: String
}

/// What `bookmarks.json` holds. `removed` remembers what left the list, so a document nobody
/// wants is not bookmarked again until somebody changes it.
struct BookmarkFile: Codable {
    var version = 1
    var cursor: Int64 = 0
    var bookmarks: [Bookmark] = []
    var removed: [String: Date] = [:]
}

/// Flight Deck's own copies, one folder per bookmark, so a document outlives the worktree or
/// scratch folder it was written in. In 14 days of real transcripts, 24 of 90 were already gone.
struct BookmarkVault: Sendable {
    let root: URL
    static let maximumBytes: Int64 = 64 * 1_048_576

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }
    func copy(of path: String, in id: UUID) -> URL { folder(id).appendingPathComponent((path as NSString).lastPathComponent) }

    /// Copies `path`, and for an HTML page the local files beside it that it names.
    func save(_ path: String, as id: UUID) throws {
        let source = URL(fileURLWithPath: path)
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.maximumBytes else { return }
        try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        try replace(copy(of: path, in: id), with: source)
        guard ["html", "htm"].contains(source.pathExtension.lowercased()),
              let html = try? String(contentsOf: source, encoding: .utf8) else { return }
        var budget = Self.maximumBytes - Int64(size)
        let base = source.deletingLastPathComponent().standardizedFileURL
        for name in Self.assets(in: html) {
            let asset = base.appendingPathComponent(name).standardizedFileURL
            // Beside or below the page only: a copy must land inside this bookmark's folder.
            guard asset.path.hasPrefix(base.path + "/"), BookmarkPaths.isFile(asset.path),
                  let bytes = try? asset.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(bytes) <= budget else { continue }
            budget -= Int64(bytes)
            let target = folder(id).appendingPathComponent(String(asset.path.dropFirst(base.path.count + 1)))
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? replace(target, with: asset)
        }
    }

    static func assets(in html: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?:src|href)\s*=\s*["']([^"'#?]+)|url\(\s*["']?([^"')#?]+)"#, options: .caseInsensitive) else { return [] }
        var seen = Set<String>()
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: html) ?? Range(match.range(at: 2), in: html) else { return nil }
            let raw = String(html[range])
            let name = raw.removingPercentEncoding ?? raw
            guard !name.contains(":"), !name.hasPrefix("/"), seen.insert(name).inserted else { return nil }
            return name
        }
    }

    /// Deletes every folder that is not one of `ids`.
    func prune(keeping ids: Set<UUID>) {
        for folder in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: folder.lastPathComponent), !ids.contains(id) else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func replace(_ target: URL, with source: URL) throws {
        let staged = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        try FileManager.default.copyItem(at: source, to: staged)
        guard rename(staged.path, target.path) == 0 else {
            try? FileManager.default.removeItem(at: staged)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// What a document is called: its own title, else its file name made readable.
enum BookmarkTitle {
    static func of(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if ["html", "htm", "md", "mdx", "markdown"].contains(ext), let file = FileHandle(forReadingAtPath: path) {
            defer { try? file.close() }
            let head = String(decoding: (try? file.read(upToCount: 65_536)) ?? Data(), as: UTF8.self)
            if let title = ext.hasPrefix("h") ? html(head) : markdown(head) { return title }
        }
        return fromName(path)
    }

    static func html(_ text: String) -> String? {
        guard let open = text.range(of: #"<title[^>]*>"#, options: [.regularExpression, .caseInsensitive]),
              let close = text.range(of: "</title>", options: .caseInsensitive, range: open.upperBound..<text.endIndex) else { return nil }
        var title = String(text[open.upperBound..<close.lowerBound])
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&middot;", "·"), ("&mdash;", "—"), ("&ndash;", "–"), ("&nbsp;", " "), ("&amp;", "&")] {
            title = title.replacingOccurrences(of: entity, with: character)
        }
        return tidy(title)
    }

    static func markdown(_ text: String) -> String? {
        var fenced = false
        for line in text.split(separator: "\n").prefix(60) {
            if line.hasPrefix("```") { fenced.toggle() }
            guard !fenced, line.hasPrefix("# ") else { continue }
            return tidy(line.dropFirst(2).replacingOccurrences(of: #"[*`_]{1,2}(\S(?:.*?\S)?)[*`_]{1,2}"#, with: "$1", options: .regularExpression))
        }
        return nil
    }

    static func fromName(_ path: String) -> String {
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        // `index.html` says nothing; its folder does.
        if ["index", "readme"].contains(stem.lowercased()) {
            let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if !folder.isEmpty, folder != "/" { return fromName(folder + ".d") }
        }
        let words = stem.replacingOccurrences(of: #"^\d{4}-\d{2}-\d{2}[-_ ]*"#, with: "", options: .regularExpression)
            .split(whereSeparator: { "-_ ".contains($0) }).joined(separator: " ")
        let name = words.isEmpty ? stem : words
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// One line, at most 120 characters; nil when blank.
    static func tidy(_ raw: String) -> String? {
        let title = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return title.isEmpty ? nil : title.count > 120 ? String(title.prefix(119)) + "…" : title
    }
}
