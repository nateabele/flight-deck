import FleetKit
import Foundation
import Observation
import UIKit

/// A file on the Mac, read in `FileLimits.textChunk` pieces as the reader scrolls toward the
/// end of what has arrived.
///
/// **Buffered because transcripts link big files.** A build log or a generated source is as
/// likely a target as a README, and fetching one whole would hold the screen on a spinner for
/// the length of a cellular download, then hand SwiftUI one `Text` it cannot lay out. So the
/// first chunk draws at once, the next is asked for only when the end of this one comes into
/// view, and `maxBuffered` is where it stops: past that the reader is told how much is left
/// rather than the phone holding the whole thing.
@MainActor
@Observable
final class FileViewerModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    let route: FileRoute
    private(set) var phase: Phase = .loading
    /// The Mac's absolute path, once the first reply names it.
    private(set) var resolvedPath: String?
    /// The file's size on the Mac, in bytes.
    private(set) var size: Int64 = 0
    /// Bytes read so far; the next request's offset.
    private(set) var loaded: Int64 = 0
    private(set) var isLoadingMore = false
    private(set) var moreFailed = false

    /// Markdown: the blocks safe to draw — the last split block is held back until the file's
    /// end arrives, because the chunk boundary may fall inside it (half a fence, half a table).
    private(set) var blocks: [PlanBlocks.Block] = []
    /// Markdown: what the lazy stack draws, one row per piece: each block's segments, with a long
    /// table cut into `tablePieces`. Made here once per chunk, not in the view's body, which runs
    /// on every change to this model.
    private(set) var pieces: [Piece] = []
    /// Text: the file in `linesPerGroup`-line runs, so a long file is many small views a lazy
    /// stack can recycle rather than one `Text` the size of the file.
    private(set) var groups: [String] = []
    private(set) var lineCount = 0
    /// Code: line `i` coloured the way the Mac's terminal colours a fence in this language
    /// (`ClaudeCodeHighlighter`), for the lines highlighted so far. A line past the end is
    /// drawn plain until a highlight that covers it lands.
    private(set) var highlightedLines: [AttributedString] = []
    /// The highlight in flight, so a test can wait on it.
    private(set) var highlightTask: Task<Void, Never>?

    private(set) var image: UIImage?
    private(set) var downsampledFrom: (width: Int, height: Int)?

    /// HTML: what serves the page and its linked files to the web view, once the first read
    /// has named the file's absolute path. The page itself is not paged in here: the web view
    /// asks for it, and for everything it links, through this.
    private(set) var htmlHandler: HTMLFileSchemeHandler?
    var htmlURL: URL? { resolvedPath.flatMap { htmlHandler?.url(for: $0) } }

    nonisolated static let linesPerGroup = 40
    /// The most rows, and bytes of rows, in one piece of a long table. A table is laid out whole,
    /// every cell measured, on the main thread: a 400 KB one in a single piece held the phone
    /// for seconds when it arrived (2026-12-09). In pieces this size the lazy stack lays out only
    /// those on screen.
    nonisolated static let tableRowsPerPiece = 12
    nonisolated static let tableBytesPerPiece = 8_192

    /// One row of a markdown file's lazy stack.
    struct Piece: Equatable {
        let id: Int
        /// The first piece of its block: block spacing above it, rather than segment spacing.
        let startsBlock: Bool
        let segment: TimelineSegment
    }

    /// The most text the phone keeps. Generous for anything a person reads on a phone, and a
    /// bound on what one screen can cost.
    static let maxBuffered: Int64 = 16 * 1_048_576
    /// How much of a code file is highlighted. highlight.js has no way to resume where it left
    /// off, so each chunk re-highlights everything before it; past this the rest stays plain
    /// rather than each new chunk costing the whole file again.
    nonisolated static let maxHighlighted = 1_048_576

    /// Strong: nothing the fleet holds points back at a viewer, so there is no cycle to break.
    private let reader: any FileReading
    private let maxPixel: Int
    /// UTF-8 bytes from the end of the last chunk that did not complete a character.
    private var carry = Data()
    /// The text decoded so far (markdown), or the unfinished last line (text).
    private var text = ""
    private var partialLine = ""
    /// The highlight stopped at `maxHighlighted`; later chunks do not restart it.
    private var highlightCapped = false

    init(route: FileRoute, reader: any FileReading, maxPixel: Int = FileViewerModel.screenPixels) {
        self.route = route
        self.reader = reader
        self.maxPixel = maxPixel
    }

    /// The device's long side in pixels: an image sent at this size fills the screen at 1:1.
    static var screenPixels: Int {
        let bounds = UIScreen.main.nativeBounds
        return Int(max(bounds.width, bounds.height))
    }

    var isComplete: Bool { loaded >= size && phase == .loaded }
    var isTruncated: Bool { loaded < size && loaded >= Self.maxBuffered }

    func start() {
        guard phase != .loaded, !isLoadingMore else { return }
        phase = .loading
        fetch()
    }

    /// The end of what is drawn has come into view.
    func loadMore() {
        guard phase == .loaded, !isLoadingMore, loaded < size, loaded < Self.maxBuffered else { return }
        moreFailed = false
        fetch()
    }

    private func fetch() {
        isLoadingMore = true
        let isImage = route.link.kind == .image
        reader.readFile(
            session: route.session, path: route.link.path, offset: loaded,
            limit: FileLimits.textChunk, maxPixel: isImage ? maxPixel : nil
        ) { [weak self] result in
            guard let self else { return }
            self.isLoadingMore = false
            switch result {
            case .success(let chunk): self.accept(chunk)
            case .failure(let error): self.fail(error)
            }
        }
    }

    private func fail(_ error: FleetRequestError) {
        if phase == .loaded { moreFailed = true; return }
        phase = .failed(Self.message(for: error, path: route.link.path))
    }

    func accept(_ chunk: WireFileChunk) {
        resolvedPath = chunk.path
        size = chunk.size
        loaded = chunk.offset + Int64(chunk.data.count)
        switch route.link.kind {
        case .image:
            guard let image = UIImage(data: chunk.data) else {
                phase = .failed("This image couldn't be decoded.")
                return
            }
            self.image = image
            if chunk.downsampled, let w = chunk.pixelWidth, let h = chunk.pixelHeight { downsampledFrom = (w, h) }
            phase = .loaded
        case .html:
            // Only the first chunk is read here, for the absolute path a relative link resolves
            // to; a small page is kept so the web view's first request needs no second trip.
            let handler = HTMLFileSchemeHandler(
                session: route.session,
                scope: HTMLFileScope(entry: chunk.path, project: reader.projectPath(of: route.session)),
                reader: reader)
            if chunk.offset == 0, chunk.isLast { handler.seed(path: chunk.path, data: chunk.data) }
            htmlHandler = handler
            phase = .loaded
        case .markdown, .text:
            // A NUL in the first chunk is a binary file with a text-looking name; drawing it
            // as replacement characters helps nobody.
            if chunk.offset == 0, chunk.data.prefix(8_192).contains(0) {
                phase = .failed("This file isn't text.")
                return
            }
            append(decode(chunk.data, final: chunk.isLast), final: chunk.isLast)
            phase = .loaded
            // Asked for a line not yet here: keep reading toward it.
            if let line = route.link.line, line > lineCount, !chunk.isLast, case .text = route.link.kind {
                loadMore()
            }
        }
    }

    /// UTF-8 decode that never splits a character across chunks: trailing bytes of an
    /// unfinished sequence wait in `carry` for the next one.
    private func decode(_ data: Data, final: Bool) -> String {
        var bytes = carry + data
        carry = Data()
        if !final {
            let cut = Self.completeUTF8Prefix(bytes)
            carry = bytes.suffix(from: bytes.startIndex + cut)
            bytes = bytes.prefix(cut)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// How many leading bytes of `bytes` end on a character boundary.
    nonisolated static func completeUTF8Prefix(_ bytes: Data) -> Int {
        let array = [UInt8](bytes.suffix(4))
        let base = bytes.count - array.count
        // Walk back over continuation bytes to the lead byte of the last sequence.
        var i = array.count - 1
        while i >= 0, array[i] & 0xC0 == 0x80 { i -= 1 }
        guard i >= 0 else { return bytes.count }
        let lead = array[i]
        let need = lead < 0x80 ? 1 : lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
        return array.count - i >= need ? bytes.count : base + i
    }

    private func append(_ piece: String, final: Bool) {
        switch route.link.kind {
        case .markdown:
            // CRLF is one `Character` in Swift, so a split on "\n" would never see it.
            text = (text + piece).replacingOccurrences(of: "\r\n", with: "\n")
            let split = PlanBlocks.split(Self.fencingFrontMatter(text)).blocks
            blocks = final ? split : Array(split.dropLast())
            pieces = Self.pieces(of: blocks)
        case .text:
            var lines = (partialLine + piece).replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            partialLine = final ? "" : (lines.popLast() ?? "")
            if final, lines.last == "" { lines.removeLast() }
            appendLines(lines)
            highlight()
        case .image, .html:
            break
        }
    }

    private func appendLines(_ lines: [String]) {
        var rest = lines[...]
        if let last = groups.last, lineCount % Self.linesPerGroup != 0 {
            let room = Self.linesPerGroup - lineCount % Self.linesPerGroup
            let take = rest.prefix(room)
            if !take.isEmpty { groups[groups.count - 1] = last + "\n" + take.joined(separator: "\n") }
            rest = rest.dropFirst(take.count)
            lineCount += take.count
        }
        while !rest.isEmpty {
            let take = rest.prefix(Self.linesPerGroup)
            groups.append(take.joined(separator: "\n"))
            rest = rest.dropFirst(take.count)
            lineCount += take.count
        }
    }

    /// Re-highlights every complete line so far, off the main thread. The whole text each time,
    /// not just the new chunk: a block comment or a string opened in one chunk colours the
    /// lines of the next, and only a pass from the top knows that.
    private func highlight() {
        guard let language = route.link.highlightLanguage, !highlightCapped, !groups.isEmpty else { return }
        var source = groups.joined(separator: "\n")
        if source.utf8.count > Self.maxHighlighted {
            source = Self.wholeLines(of: source, upTo: Self.maxHighlighted)
            highlightCapped = true
        }
        highlightTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let lines = ClaudeCodeHighlightEngine.shared.lines(for: source, language: language) else { return }
            let attributed = lines.map(ClaudeCodeHighlighter.attributed)
            await self?.accept(highlighted: attributed)
        }
    }

    private func accept(highlighted: [AttributedString]) {
        // Passes only ever cover more text, and a parse runs left to right, so the longer one
        // is the newer: an older pass that finishes late must not replace more with less.
        guard highlighted.count >= highlightedLines.count else { return }
        highlightedLines = highlighted
    }

    /// The longest prefix of `text` at most `limit` UTF-8 bytes that ends at a line break.
    nonisolated static func wholeLines(of text: String, upTo limit: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > limit else { return text }
        let cut = utf8.index(utf8.startIndex, offsetBy: limit)
        guard let newline = utf8[..<cut].lastIndex(of: UInt8(ascii: "\n")) else { return "" }
        return String(text[..<newline])
    }

    static func pieces(of blocks: [PlanBlocks.Block]) -> [Piece] {
        var pieces: [Piece] = []
        for block in blocks {
            var first = true
            for segment in PlanReaderStyle.segments(of: block.text) {
                let parts: [TimelineSegment]
                if case .richBlock(let text) = segment {
                    parts = tablePieces(text, maxRows: tableRowsPerPiece, maxBytes: tableBytesPerPiece).map(TimelineSegment.richBlock)
                } else {
                    parts = [segment]
                }
                for part in parts {
                    pieces.append(Piece(id: pieces.count, startsBlock: first, segment: part))
                    first = false
                }
            }
        }
        return pieces
    }

    /// A pipe table longer than `maxRows` rows or `maxBytes` bytes of rows, as consecutive
    /// tables that each repeat its header and delimiter rows; anything else, whole. A row larger
    /// than `maxBytes` is a piece of its own, never cut.
    nonisolated static func tablePieces(_ text: String, maxRows: Int, maxBytes: Int) -> [String] {
        guard text.utf8.count > maxBytes || text.utf8.lazy.filter({ $0 == 10 }).count > maxRows + 1,
              PipeTable.parse(text) != nil
        else { return [text] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let head = lines[0] + "\n" + lines[1]
        var pieces: [String] = []
        var rows: [Substring] = []
        var bytes = 0
        for row in lines.dropFirst(2) {
            if !rows.isEmpty, rows.count >= maxRows || bytes + row.utf8.count > maxBytes {
                pieces.append(([head] + rows).joined(separator: "\n"))
                rows = []
                bytes = 0
            }
            rows.append(row)
            bytes += row.utf8.count + 1
        }
        if !rows.isEmpty || pieces.isEmpty { pieces.append(([head] + rows).joined(separator: "\n")) }
        return pieces
    }

    /// YAML front matter (a skill's, a post's) as a fenced block. Left alone, its closing
    /// `---` turns the lines above it into one large setext heading.
    nonisolated static func fencingFrontMatter(_ markdown: String) -> String {
        guard markdown.hasPrefix("---\n") else { return markdown }
        let body = markdown.dropFirst(4)
        guard let close = body.range(of: "\n---\n") ?? (body.hasSuffix("\n---") ? body.range(of: "\n---", options: .backwards) : nil)
        else { return markdown }
        return "```yaml\n" + body[..<close.lowerBound] + "\n```\n" + body[close.upperBound...]
    }

    /// The error a reader sees, in words about the file rather than about the socket.
    nonisolated static func message(for error: FleetRequestError, path: String) -> String {
        switch error {
        case .disconnected:
            return "Not connected to your Mac."
        case .server(let code):
            switch code {
            case "not_found": return "Couldn't find \(path) on your Mac."
            case "unknown_session": return "This session is no longer open on your Mac."
            case "not_an_image": return "This file isn't an image the Mac can read."
            case "unsupported", "unhandled": return "Update Flight Deck on your Mac to open files from the phone."
            default: return "Couldn't read this file."
            }
        }
    }
}
