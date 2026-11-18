import FleetKit
import Foundation
import SwiftUI

/// Bare file paths in an agent's prose — `docs/MOBILE.md`, `` `Sources/Foo.swift:42` ``,
/// `~/notes/plan.md`, `/Users/…/shot.png` — turned into the same `file://` links a
/// `[text](path)` already is, **but only once the Mac has confirmed the file exists.**
///
/// **Why confirmed, and not just shape-matched.** Prose is full of things that look like file
/// names and are not files: `Node.js`, `v0.3.3`, a path the agent is about to create, a file in
/// another repo. A link that opens a viewer saying "not found" is worse than no link, and a
/// shape rule tight enough to avoid that would miss the paths that matter. So the scan here is
/// deliberately loose and the Mac is the judge: `file.read` with `limit: 0` resolves the path
/// exactly as a tap would (against every folder the agent worked in — `FileReadService.resolve`)
/// and answers the absolute path or `not_found`, reading no bytes. An existing Mac already
/// answers it, so this needs no wire change and works against a Mac older than this phone.
///
/// **Rewritten in the Markdown, before any renderer sees it.** A confirmed path becomes
/// `[path](file:///abs/path#L42)` in the text handed to `TimelineProseText` and MarkdownUI
/// alike, so both renderers link it the way they already link a markdown link, the bare-URL
/// pass skips it as an existing link, and the tap goes through `FileLinkRouting` unchanged.
enum FilePathLinks {
    /// One path-shaped token. `range` covers the backticks too when `codeSpan` is set, so the
    /// rewrite can keep the span as code inside the link: `` [`docs/x.md`](file://…) ``.
    struct Candidate: Equatable {
        let range: NSRange
        let link: LocalFileLink
        let codeSpan: Bool
    }

    /// Path-shaped: optional `/`, `~/`, `./` or `../`, then segments, ending in a name with an
    /// extension, then an optional `:42`, `:42:7` or `#L42-L50`. A folder may be a dot folder
    /// (`.design-scratch/`, `.claude/`, `~/.config/`): agents write scratch files there all the
    /// time. The lookarounds keep it from starting mid-word, mid-URL (`://`), or mid-path, and
    /// from ending inside a longer token.
    /// Whether the extension is one the phone can show is `LocalFileLink.kind`'s call, after.
    private static let pathPattern = try! NSRegularExpression(pattern: #"""
        (?<![\w/.~:@%=+-])(?:~/|\.{1,2}/|/)?(?:\.?[\w@+-][\w.@+-]*/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,10}(?::\d+(?::\d+)?|#L\d+(?:-L?\d+)?)?(?![\w/@+-]|\.[\w])
        """#)
    /// A single-line code span; `$2` is its content.
    static let codeSpanPattern = try! NSRegularExpression(pattern: #"(`+)([^`\n]+?)\1(?!`)"#)
    /// Text that is already a link, or a link's target: `[x](y)`, `![x](y)`, `<y>`.
    static let linkPattern = try! NSRegularExpression(pattern: #"!?\[[^\]\n]*\]\([^)\n]*\)|<[^>\s]+>"#)

    /// Every path-shaped token in `markdown` that is not inside a fenced block, a markdown link,
    /// a web address, or a code span holding more than the path (`cat docs/x.md` is a command,
    /// not a reference). A code span that is exactly the path counts — it is how agents write a
    /// file reference almost every time.
    static func candidates(in markdown: String) -> [Candidate] {
        let string = markdown as NSString
        guard string.length > 3, markdown.contains(".") else { return [] }
        let full = NSRange(location: 0, length: string.length)
        var excluded = fencedRanges(in: markdown)
        excluded += linkPattern.matches(in: markdown, range: full).map(\.range)
        // Only a real web address: a scheme or `www.`. `NSDataDetector` also calls `x.rs` and
        // `y.md` domains, and those are exactly the names this exists to link.
        excluded += URLLinkDetection.matches(in: markdown).map(\.range).filter { range in
            let text = string.substring(with: range)
            return text.contains("://") || text.lowercased().hasPrefix("www.")
        }

        var found: [Candidate] = []
        var spans: [NSRange] = []
        for span in codeSpanPattern.matches(in: markdown, range: full) {
            spans.append(span.range)
            guard !overlaps(span.range, excluded) else { continue }
            let content = string.substring(with: span.range(at: 2)).trimmingCharacters(in: .whitespaces)
            let whole = NSRange(location: 0, length: (content as NSString).length)
            guard let match = pathPattern.firstMatch(in: content, range: whole), match.range == whole,
                  let link = LocalFileLink(string: content)
            else { continue }
            found.append(Candidate(range: span.range, link: link, codeSpan: true))
        }
        excluded += spans
        for match in pathPattern.matches(in: markdown, range: full) where !overlaps(match.range, excluded) {
            guard let link = LocalFileLink(string: string.substring(with: match.range)) else { continue }
            found.append(Candidate(range: match.range, link: link, codeSpan: false))
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    /// `markdown` with every candidate `resolve` answers an absolute path for rewritten as a
    /// `file://` link to that path; the rest left exactly as written.
    static func rewrite(_ markdown: String, candidates: [Candidate], resolve: (LocalFileLink) -> String?) -> String {
        let string = markdown as NSString
        var output = ""
        var cursor = 0
        for candidate in candidates {
            guard candidate.range.location >= cursor, let absolute = resolve(candidate.link) else { continue }
            output += string.substring(with: NSRange(location: cursor, length: candidate.range.location - cursor))
            let original = string.substring(with: candidate.range)
            let text = candidate.codeSpan ? original : escaped(original)
            output += "[\(text)](\(target(absolute, line: candidate.link.line)))"
            cursor = NSMaxRange(candidate.range)
        }
        guard cursor > 0 else { return markdown }
        output += string.substring(from: cursor)
        return output
    }

    /// `file:///abs/path#L42` — percent-encoded by `URL`, so a space or a parenthesis in the
    /// path cannot end the markdown link early. `LocalFileLink` reads the line back off `#L`.
    static func target(_ absolute: String, line: Int?) -> String {
        let url = URL(fileURLWithPath: absolute).absoluteString
            .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
        return line.map { url + "#L\($0)" } ?? url
    }

    /// A bare path as link text: `__init__.py` must not turn bold on the way through.
    private static func escaped(_ text: String) -> String {
        var out = ""
        for character in text {
            if "\\*_[]<>`".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    private static func overlaps(_ range: NSRange, _ ranges: [NSRange]) -> Bool {
        ranges.contains { NSIntersectionRange($0, range).length > 0 }
    }

    /// Lines inside ``` or ~~~ fences, fences included. `TimelineSegmenter` already splits
    /// fenced blocks out of prose; this is for the rich blocks (lists, quotes) that can hold one.
    static func fencedRanges(in markdown: String) -> [NSRange] {
        guard markdown.contains("```") || markdown.contains("~~~") else { return [] }
        let string = markdown as NSString
        var ranges: [NSRange] = []
        var open: (start: Int, fence: String)?
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byLines) { line, range, enclosing, _ in
            let trimmed = (line ?? "").trimmingCharacters(in: .whitespaces)
            if let current = open {
                if trimmed.hasPrefix(current.fence) {
                    ranges.append(NSRange(location: current.start, length: NSMaxRange(enclosing) - current.start))
                    open = nil
                }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                open = (range.location, String(trimmed.prefix(3)))
            }
        }
        if let current = open {
            ranges.append(NSRange(location: current.start, length: string.length - current.start))
        }
        return ranges
    }
}

/// What the Mac said about each path one session's prose names: there (at this absolute path),
/// not there, or not asked yet.
///
/// **Cheap by construction.** Each distinct path is asked about once per session (a `missing`
/// answer is asked again after `missingRetry`, since agents write paths before creating them),
/// at most `maxInFlight` at a time, and answers are published in one batch rather than one
/// SwiftUI invalidation each. Only views whose text names a path read `revision`, so a reply
/// re-renders the rows that could change and no others. The scan itself is memoized per text.
@MainActor
@Observable
final class FilePathIndex {
    enum State: Equatable {
        case pending
        case exists(String)
        case missing(Date)
    }

    /// Bumped once per batch of answers; the only property a view's body observes.
    private(set) var revision = 0

    @ObservationIgnored private let session: UUID
    @ObservationIgnored private let reader: any FileReading
    @ObservationIgnored private(set) var states: [String: State] = [:]
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var inFlight = 0
    @ObservationIgnored private var publishScheduled = false
    @ObservationIgnored private var drainScheduled = false
    @ObservationIgnored private var scans: [String: [FilePathLinks.Candidate]] = [:]
    @ObservationIgnored private var rewrites: [String: (revision: Int, text: String)] = [:]
    /// How many probes this index has sent, kept for the tests that pin the "once per path" rule.
    @ObservationIgnored private(set) var probeCount = 0

    static let maxInFlight = 4
    /// A runaway transcript (a `find` pasted as prose) must not become thousands of requests.
    static let maxPaths = 2_000
    static let missingRetry: TimeInterval = 60
    private static let memoLimit = 1_000

    init(session: UUID, reader: any FileReading) {
        self.session = session
        self.reader = reader
    }

    private static var shared: [UUID: FilePathIndex] = [:]

    /// One per session for the life of the process, so a screen pushed twice asks nothing twice.
    static func `for`(session: UUID, reader: any FileReading) -> FilePathIndex {
        if let index = shared[session], index.reader === reader { return index }
        let index = FilePathIndex(session: session, reader: reader)
        shared[session] = index
        return index
    }

    /// `markdown` with its confirmed paths linked. Text that names no path returns untouched
    /// without reading `revision`, so its view never re-renders on this index's account.
    func linking(_ markdown: String, directory: String? = nil) -> String {
        let candidates = scan(markdown)
        guard !candidates.isEmpty else { return markdown }
        let current = revision
        if let memo = rewrites[markdown], memo.revision == current { return memo.text }
        let text = FilePathLinks.rewrite(markdown, candidates: candidates) { link in
            resolvedPath(of: link.resolved(against: directory).path)
        }
        if rewrites.count >= Self.memoLimit { rewrites.removeAll(keepingCapacity: true) }
        rewrites[markdown] = (current, text)
        return text
    }

    /// The absolute path when the Mac confirmed it, else `nil` — and the question asked, if it
    /// has not been yet.
    func resolvedPath(of path: String) -> String? {
        switch states[path] {
        case .exists(let absolute): return absolute
        case .pending: return nil
        case .missing(let at) where Date().timeIntervalSince(at) < Self.missingRetry: return nil
        case .missing, nil:
            guard states.count < Self.maxPaths || states[path] != nil else { return nil }
            states[path] = .pending
            queue.append(path)
            scheduleDrain()
            return nil
        }
    }

    private func scan(_ markdown: String) -> [FilePathLinks.Candidate] {
        if let cached = scans[markdown] { return cached }
        let found = FilePathLinks.candidates(in: markdown)
        if scans.count >= Self.memoLimit { scans.removeAll(keepingCapacity: true) }
        scans[markdown] = found
        return found
    }

    /// Asked for during a view's body, sent after it: a request must not go out, or a reply
    /// complete synchronously, in the middle of SwiftUI evaluating a view.
    private func scheduleDrain() {
        guard !drainScheduled else { return }
        drainScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.drainScheduled = false
            self?.drain()
        }
    }

    private func drain() {
        while inFlight < Self.maxInFlight, !queue.isEmpty {
            let path = queue.removeFirst()
            inFlight += 1
            probeCount += 1
            reader.readFile(session: session, path: path, offset: 0, limit: 0, maxPixel: nil) { [weak self] result in
                self?.settle(path, result)
            }
        }
    }

    private func settle(_ path: String, _ result: Result<WireFileChunk, FleetRequestError>) {
        inFlight -= 1
        switch result {
        case .success(let chunk): states[path] = .exists(chunk.path)
        // Not an answer about the file: ask again the next time a view names it.
        case .failure(.disconnected): states[path] = nil
        case .failure: states[path] = .missing(Date())
        }
        if case .exists? = states[path] { schedulePublish() }
        scheduleDrain()
    }

    /// Stands in for a batch of answers landing, for the test that pins which views observe.
    func forceRevisionForTesting() { revision += 1 }

    /// One invalidation per burst of answers. Only a path found changes any text, so only that
    /// publishes; a `missing` answer leaves every rendering exactly as it was.
    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            publishScheduled = false
            revision += 1
        }
    }
}

/// The index and the folder relative paths mean, for the screen being drawn. Set by
/// `FileLinkRouting`, which is where a screen already says which session its links belong to.
@MainActor
struct FilePathLinking {
    let index: FilePathIndex
    let directory: String?

    func linking(_ markdown: String) -> String {
        index.linking(markdown, directory: directory)
    }
}

extension EnvironmentValues {
    @Entry var filePathLinking: FilePathLinking? = nil
}
