import FleetKit
import Foundation
import IntakeKit

/// The tower investigator's read-only lookups: search, read and events over a session's
/// transcript, its commands and their output, and its subagents' transcripts.
///
/// Reads only. It holds the fleet's view (to resolve handles), where each session's transcript
/// is, the search index and the projects — never the store's mutating half and never the
/// executor — so nothing a transcript says can reach an action through here.
///
/// Every result is text for the investigator alone, cut to `TowerInvestigation.resultLimit`.
/// Offsets printed in it are the timeline's byte cursors, which `read` and `events` take back.
/// Nothing here logs: transcript text is never logged or written to disk.
@MainActor
final class TowerLookups: TowerLookupPort {
    /// Pages of 200 items a search reads back from the latest, per file. Search's index covers
    /// the rest of a long conversation's text, but not its commands and output (the index takes
    /// text blocks only), so this is how far back "did the tests fail?" can see output.
    static let scanPages = 10
    static let scanPagesPerSubagent = 2
    static let maxHits = 12
    /// One item's text in a read: long output is cut in the middle, because both ends matter
    /// (a command's first lines say what ran, its last lines say how it ended).
    static let itemLimit = 800

    private let view: () -> TowerFleetView
    private let source: (UUID) -> TimelineSource
    private let conversation: (UUID) -> String?
    private let index: () -> SearchIndex?
    private let projects: () -> [String]

    init(view: @escaping () -> TowerFleetView, source: @escaping (UUID) -> TimelineSource,
         conversation: @escaping (UUID) -> String?, index: @escaping () -> SearchIndex?,
         projects: @escaping () -> [String]) {
        self.view = view
        self.source = source
        self.conversation = conversation
        self.index = index
        self.projects = projects
    }

    /// Over the real store. `store.searchIndex` is read per lookup: it is set after launch.
    convenience init(store: SessionStore, view: @escaping () -> TowerFleetView) {
        self.init(
            view: view,
            source: { [weak store] in store?.timelineSource(of: $0) ?? .unknownSession },
            conversation: { [weak store] id in
                store?.repos.lazy.flatMap(\.sessions).first { $0.id == id }?.pinnedConversationID.uuidString
            },
            index: { [weak store] in store?.searchIndex },
            projects: { [weak store] in store?.repos.map(\.url.path) ?? [] })
    }

    /// The same lookups with handles read from `snapshot` rather than the live sidebar. Handles
    /// are positions, so the ones the action model chose mean the sessions in its snapshot; an
    /// investigation runs up to half a minute later, and a session opened or closed above would
    /// otherwise shift "s2" onto another session. Each session's transcript is still read live.
    func pinned(to snapshot: TowerFleetView) -> TowerLookups {
        TowerLookups(view: { snapshot }, source: source, conversation: conversation, index: index, projects: projects)
    }

    func run(_ lookup: TowerLookup) async -> String {
        let text: String
        switch lookup {
        case .search(let session, let words): text = await search(session, words: words)
        case .read(let session, let at, let count): text = await read(session, at: at, count: count)
        case .events(let session, let before): text = await events(session, before: before)
        }
        return TowerInvestigation.capped(text)
    }

    // MARK: resolving

    private struct Target: Sendable {
        let id: UUID
        let handle: String
        let name: String
        let agent: AgentID
        let url: URL
        /// Set when the handle names a subagent (`s1:a1b2c3d4`); `url` is then its own file.
        let subagent: String?
    }

    /// Why a handle could not be read, as the line the investigator gets instead.
    private struct Unreadable: Error { let line: String }

    private func target(_ handle: String) -> Result<Target, Unreadable> {
        let parts = handle.split(separator: ":", maxSplits: 1).map(String.init)
        let base = parts.first ?? handle
        guard let s = view().sessions.first(where: { $0.handle == base }) else {
            return .failure(Unreadable(line: "There is no session \(handle)."))
        }
        switch source(s.id) {
        case .unknownSession: return .failure(Unreadable(line: "\(s.name) is gone."))
        case .noTranscript: return .failure(Unreadable(line: "\(s.name) has no transcript."))
        case .file(let agent, let url):
            guard parts.count == 2 else {
                return .success(Target(id: s.id, handle: base, name: s.name, agent: agent, url: url, subagent: nil))
            }
            // The id came from the model: validated by the adapter before any path is built.
            guard let file = agent.openPromptReader?.subagentTranscript(for: url, agent: parts[1]) else {
                return .failure(Unreadable(line: "\(s.name) has no subagent \(parts[1])."))
            }
            return .success(Target(id: s.id, handle: handle, name: s.name, agent: agent, url: file,
                                   subagent: parts[1]))
        }
    }

    /// The subagent ids with a transcript of their own beside this one, from the files there.
    private static func subagents(of target: Target) -> [String] {
        guard target.subagent == nil,
              let dir = target.agent.openPromptReader?.subagentTranscripts(for: target.url),
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.sorted().compactMap { name in
            guard name.hasPrefix("agent-"), name.hasSuffix(".jsonl") else { return nil }
            let id = String(name.dropFirst("agent-".count).dropLast(".jsonl".count))
            return SubagentID.isValid(id) ? id : nil
        }
    }

    // MARK: reading

    /// Off the main actor, as `TimelineService` reads: a page parses large records.
    private nonisolated static func page(_ target: Target, url: URL, anchor: TimelineAnchor, limit: Int,
                                         sidechain: Bool) async -> TimelinePage? {
        let (id, agent) = (target.id, target.agent)
        return await Task.detached(priority: .utility) {
            try? TimelineReader.page(session: id, agent: agent, url: url, anchor: anchor, limit: limit,
                                     sidechain: sidechain).get()
        }.value
    }

    private func read(_ handle: String, at: Int?, count: Int) async -> String {
        let target: Target
        switch self.target(handle) {
        case .failure(let refused): return refused.line
        case .success(let t): target = t
        }
        let count = min(max(count, 1), 50)
        guard let page = await Self.page(target, url: target.url, anchor: at.map { .around($0) } ?? .latest,
                                         limit: count, sidechain: target.subagent != nil) else {
            return "\(target.name)'s transcript can't be read right now."
        }
        let lines = page.items.compactMap { Self.line($0, limit: Self.itemLimit) }
        var out = ["\(target.handle) \(target.name), items \(page.start) to \(page.end):"]
        out += lines.isEmpty ? ["(nothing here)"] : lines
        if page.hasMore { out.append("Earlier items: read at \(page.start).") }
        return out.joined(separator: "\n")
    }

    private func events(_ handle: String, before: Int?) async -> String {
        let target: Target
        switch self.target(handle) {
        case .failure(let refused): return refused.line
        case .success(let t): target = t
        }
        guard let page = await Self.page(target, url: target.url, anchor: before.map { .before($0) } ?? .latest,
                                         limit: TimelineLimits.maxLimit, sidechain: target.subagent != nil) else {
            return "\(target.name)'s transcript can't be read right now."
        }
        let events = page.items.compactMap(Self.event)
        // Newest kept when they do not all fit: the newest are what a "what's it doing" is about,
        // and the footer says how to go further back.
        let header = "\(target.handle) \(target.name), turns and commands:"
        var kept: [String] = []
        var size = header.count + 80
        var first = page.start
        for (offset, line) in events.reversed() {
            guard size + line.count + 1 <= TowerInvestigation.resultLimit else { break }
            kept.insert(line, at: 0)
            size += line.count + 1
            first = offset
        }
        var out = [header] + (kept.isEmpty ? ["(nothing here)"] : kept)
        if page.hasMore || kept.count < events.count { out.append("Earlier: events before \(first).") }
        return out.joined(separator: "\n")
    }

    // MARK: search

    private struct Hit: Sendable {
        let label: String
        let offset: Int
        let line: String
    }

    private func search(_ handle: String, words: String) async -> String {
        let target: Target
        switch self.target(handle) {
        case .failure(let refused): return refused.line
        case .success(let t): target = t
        }
        let terms = words.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return "Nothing to search for." }

        // The transcript itself, then each subagent's: commands and output are only found here.
        var hits = await Self.scan(target, url: target.url, label: target.handle, terms: terms,
                                   pages: Self.scanPages, sidechain: target.subagent != nil)
        for sub in Self.subagents(of: target) {
            guard hits.count < Self.maxHits,
                  let file = target.agent.openPromptReader?.subagentTranscript(for: target.url, agent: sub) else { break }
            hits += await Self.scan(target, url: file, label: "\(target.handle):\(sub)", terms: terms,
                                    pages: Self.scanPagesPerSubagent, sidechain: true)
        }
        // The index reaches text further back than the scan, asked for this session's
        // conversation only, in SQL: a global top-N filtered afterwards loses an old hit to
        // every other session's newer ones for any common word. Both spellings of the id: the
        // tab's is uppercase, claude's file names (what the index holds) are lowercase.
        if target.subagent == nil, let index = index(), let match = FTS5Query.match(for: words),
           let conversation = conversation(target.id),
           let found = try? index.search(match, conversations: Array(Set([conversation, conversation.lowercased()])),
                                         projects: projects(), limit: 50) {
            let seen = Set(hits.filter { $0.label == target.handle }.map(\.offset))
            for hit in found where !seen.contains(hit.offset) {
                let snippet = hit.snippet.replacingOccurrences(of: "\u{2}", with: "")
                    .replacingOccurrences(of: "\u{3}", with: "")
                hits.append(Hit(label: target.handle, offset: hit.offset,
                                line: "[at \(hit.offset), \(Self.time(hit.timestamp))] text: \(Self.flat(snippet))"))
            }
        }
        guard !hits.isEmpty else { return "No match for \"\(words)\" in \(target.name)." }
        let shown = hits.prefix(Self.maxHits).map { $0.label == target.handle ? $0.line : "\($0.label) \($0.line)" }
        var out = ["\(target.handle) \(target.name), matches for \"\(words)\":"] + shown
        if hits.count > Self.maxHits { out.append("(\(hits.count - Self.maxHits) more; search more narrowly)") }
        return out.joined(separator: "\n")
    }

    /// Items with every term, newest first, reading back up to `pages` pages.
    private nonisolated static func scan(_ target: Target, url: URL, label: String, terms: [String],
                                         pages: Int, sidechain: Bool) async -> [Hit] {
        var hits: [Hit] = []
        var anchor = TimelineAnchor.latest
        for _ in 0..<pages {
            if Task.isCancelled { break }
            guard let page = await page(target, url: url, anchor: anchor, limit: TimelineLimits.maxLimit,
                                        sidechain: sidechain) else { break }
            for item in page.items.reversed() {
                let haystack = [item.body.text, item.body.summary ?? "", item.body.tool ?? ""]
                    .joined(separator: " ").lowercased()
                guard terms.allSatisfy({ haystack.contains($0) }),
                      let line = line(item, limit: 300, around: terms.first) else { continue }
                hits.append(Hit(label: label, offset: offset(of: item), line: line))
                if hits.count >= maxHits { return hits }
            }
            guard page.hasMore, page.start > 0 else { break }
            anchor = .before(page.start)
        }
        return hits
    }

    // MARK: rendering

    /// `"<offset>#<index>"`: the record's line, which is what every anchor takes.
    private nonisolated static func offset(of item: TimelineItem) -> Int {
        Int(item.id.prefix { $0 != "#" }) ?? 0
    }

    /// One item as a line the model can quote: where it is, when, who, and what.
    private nonisolated static func line(_ item: TimelineItem, limit: Int, around term: String? = nil) -> String? {
        let body = item.body
        let what: String
        switch item.kind {
        case .userTurn: what = "person said: " + clip(body.text, limit, around: term)
        case .assistantText: what = "agent said: " + clip(body.text, limit, around: term)
        case .toolCall: what = "ran \(body.tool ?? "a tool"): " + clip(body.summary ?? body.text, limit, around: term)
        case .toolResult:
            what = "output\(body.isError ? " (error)" : "")\(body.tool.map { " of \($0)" } ?? ""): "
                + clip(body.text, limit, around: term)
        case .prompt: what = "asked the person: " + clip(body.summary ?? body.text, limit, around: term)
        case .systemNotice: what = "notice: " + clip(body.text, limit, around: term)
        case .thinking, .unknown: return nil
        }
        return "[at \(offset(of: item))\(item.at.map { ", " + short($0) } ?? "")] " + what
    }

    /// The turns and commands of `events`: what the person asked, what ran, and what failed.
    private nonisolated static func event(_ item: TimelineItem) -> (Int, String)? {
        let body = item.body
        let what: String
        switch item.kind {
        case .userTurn: what = "person said: " + clip(body.text, 120)
        case .toolCall: what = "ran \(body.tool ?? "a tool"): " + clip(body.summary ?? body.text, 120)
        case .toolResult where body.isError: what = "error: " + clip(body.text, 120)
        case .prompt: what = "asked the person: " + clip(body.summary ?? body.text, 120)
        default: return nil
        }
        let at = offset(of: item)
        return (at, "[at \(at)\(item.at.map { ", " + short($0) } ?? "")] " + what)
    }

    /// Whitespace collapsed (a tool call's text is pretty-printed JSON), then cut: around `term`
    /// when it is far in, else head and tail.
    private nonisolated static func clip(_ text: String, _ limit: Int, around term: String? = nil) -> String {
        let flat = flat(text)
        guard flat.count > limit else { return flat }
        if let term, let hit = flat.range(of: term, options: .caseInsensitive) {
            let start = flat.index(hit.lowerBound, offsetBy: -(limit / 3), limitedBy: flat.startIndex) ?? flat.startIndex
            let end = flat.index(start, offsetBy: limit, limitedBy: flat.endIndex) ?? flat.endIndex
            return (start > flat.startIndex ? "…" : "") + String(flat[start..<end]) + (end < flat.endIndex ? "…" : "")
        }
        return String(flat.prefix(limit / 2)) + " … " + String(flat.suffix(limit / 2))
    }

    private nonisolated static func flat(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// "2026-12-18T10:02:10.000Z" → "2026-12-18 10:02:10Z": readable, and still a time the
    /// model can say ("at two past ten").
    private nonisolated static func short(_ iso: String) -> String {
        var s = iso.replacingOccurrences(of: "T", with: " ")
        if let dot = s.firstIndex(of: "."), let z = s.lastIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }), z > dot {
            s.removeSubrange(dot..<z)
        }
        return s
    }

    private nonisolated static func time(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        return short(f.string(from: date))
    }
}
