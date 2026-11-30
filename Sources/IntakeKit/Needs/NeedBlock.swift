import Foundation

/// The `fd-need` fenced block that holds a need's JSON in a need bead's description.
public enum NeedBlock {
    public static let fenceInfo = "fd-need"

    /// `description` followed by the need as a fenced block.
    public static func appending(_ need: Need, to description: String) -> String {
        let json = (try? IntakeJSON.encoder.encode(need)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let prose = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return (prose.isEmpty ? "" : prose + "\n\n") + "```\(fenceInfo)\n\(json)\n```\n"
    }

    /// The first `fd-need` block that decodes to a usable need; nil when there is none. A need
    /// that is `inferred` or `blocked` without evidence is not usable.
    public static func parse(in description: String) -> Need? {
        for fence in fences(in: description) {
            guard let data = fence.body.data(using: .utf8),
                  let need = try? IntakeJSON.decoder.decode(Need.self, from: data) else { continue }
            if need.source != .declared,
               need.evidence?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true { continue }
            return need
        }
        return nil
    }

    /// `description` without its `fd-need` blocks, trailing blank lines trimmed.
    public static func stripping(from description: String) -> String {
        let lines = description.split(separator: "\n", omittingEmptySubsequences: false)
        var drop = Set<Int>()
        for fence in fences(in: description) { drop.formUnion(fence.lines) }
        let kept = lines.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The `fd-need` fences, in order, with the line indices each spans. A fence opens with three
    /// or more backticks or tildes and closes with the same character, at least as many. One
    /// still open at the end runs to the end, as in `BlockerForm`.
    private static func fences(in text: String) -> [(body: String, lines: Range<Int>)] {
        var out: [(body: String, lines: Range<Int>)] = []
        var open: (marker: Character, count: Int, start: Int)?
        var body: [Substring] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = open {
                let run = trimmed.prefix { $0 == fence.marker }.count
                if run >= fence.count, trimmed.dropFirst(run).allSatisfy(\.isWhitespace) {
                    out.append((body.joined(separator: "\n"), fence.start..<index + 1))
                    open = nil; body = []
                } else {
                    body.append(line)
                }
                continue
            }
            guard let first = trimmed.first, first == "`" || first == "~" else { continue }
            let run = trimmed.prefix { $0 == first }.count
            guard run >= 3 else { continue }
            let info = trimmed.dropFirst(run).trimmingCharacters(in: .whitespaces)
            if info.split(separator: " ").first.map(String.init)?.lowercased() == fenceInfo {
                open = (first, run, index)
            }
        }
        if let fence = open, !body.isEmpty { out.append((body.joined(separator: "\n"), fence.start..<lines.count)) }
        return out
    }
}
