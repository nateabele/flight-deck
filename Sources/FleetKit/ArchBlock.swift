import Foundation

/// An `fd-arch` fenced block in a plan: where it is and what it says. The Mac's `MarkdownStyler`
/// and the phone's plan reader find the blocks here, the way they find `fd-visual` ones through
/// `VisualFenceInfo`, so the two cannot disagree about which fences are architecture blocks.
///
/// IntakeKit keeps a copy of the fence rule (`PlanArchKeys`) for change-set validation;
/// `ArchOutlineCrossCheckTests` pins both to the same plans.
public struct ArchBlock: Equatable, Sendable {
    /// The opening fence line through the end of the closing fence line (the plan's end when the
    /// fence is never closed), in UTF-16 units like the styler's `NSRange`s. Excludes the final newline.
    public var range: NSRange
    /// The lines between the fences, or to the end of the plan for an unclosed fence.
    public var bodyRange: NSRange
    /// The body text: `ArchOutline.parse` takes it.
    public var body: String
    /// The fence's info string (`fd-arch`).
    public var info: String
    /// False for a fence that runs to the end of the plan, like any fenced block.
    public var isClosed: Bool

    /// Whether `info` makes a fence an architecture block: its first word is `fd-arch`.
    public static func isArchInfo(_ info: String) -> Bool {
        info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first == "fd-arch"
    }

    // Fence scanning follows the editor's rules (CommonMark): a closer has the same character, at
    // least the opener's length and no info string; a backtick opener's info has no backtick; up to
    // three spaces indent.
    private struct Fence { var char: Character; var length: Int; var info: String }

    private static func fenceOpen(_ line: Substring) -> Fence? {
        let t = line.drop(while: { $0 == " " })
        guard line.count - t.count <= 3, let c = t.first, c == "`" || c == "~" else { return nil }
        let run = t.prefix(while: { $0 == c })
        guard run.count >= 3 else { return nil }
        let info = t.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
        if c == "`", info.contains("`") { return nil }
        return Fence(char: c, length: run.count, info: info)
    }

    private static func isClose(_ line: Substring, of f: Fence) -> Bool {
        guard let o = fenceOpen(line) else { return false }
        return o.char == f.char && o.length >= f.length && o.info.isEmpty
    }

    /// Every `fd-arch` block in `plan`, in order. Nothing inside another fence is a block.
    public static func blocks(in plan: String) -> [ArchBlock] {
        var lines: [(text: Substring, start: Int, end: Int)] = []
        var offset = 0
        // `components`, not `split`: a Swift `Character` is "\r\n" as one, so splitting on "\n" misses CRLF.
        for raw in plan.components(separatedBy: "\n") {
            let text = Substring(raw.hasSuffix("\r") ? String(raw.dropLast()) : raw)
            let length = text.utf16.count
            lines.append((text, offset, offset + length))
            offset += raw.utf16.count + 1
        }
        var out: [ArchBlock] = []
        var i = 0
        while i < lines.count {
            guard let open = fenceOpen(lines[i].text) else { i += 1; continue }
            var j = i + 1
            while j < lines.count, !isClose(lines[j].text, of: open) { j += 1 }
            let closed = j < lines.count
            if isArchInfo(open.info) {
                let last = closed ? j : lines.count - 1
                let bodyLines = lines[(i + 1)..<j]
                let bodyStart = i + 1 < lines.count ? lines[i + 1].start : lines[i].end
                let bodyEnd = bodyLines.last?.end ?? bodyStart
                out.append(ArchBlock(
                    range: NSRange(location: lines[i].start, length: lines[last].end - lines[i].start),
                    bodyRange: NSRange(location: bodyStart, length: max(0, bodyEnd - bodyStart)),
                    body: bodyLines.map { String($0.text) }.joined(separator: "\n"),
                    info: open.info, isClosed: closed))
            }
            i = j + 1
        }
        return out
    }
}
