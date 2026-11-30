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
            guard let data = fence.data(using: .utf8),
                  let need = try? IntakeJSON.decoder.decode(Need.self, from: data) else { continue }
            if need.source != .declared,
               need.evidence?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true { continue }
            return need
        }
        return nil
    }

    /// The `fd-need` fences' bodies, in order. A fence opens with three or more backticks or
    /// tildes and closes with the same character, at least as many. One still open at the end
    /// runs to the end, as in `BlockerForm`.
    private static func fences(in text: String) -> [String] {
        var out: [String] = []
        var open: (marker: Character, count: Int)?
        var body: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = open {
                let run = trimmed.prefix { $0 == fence.marker }.count
                if run >= fence.count, trimmed.dropFirst(run).allSatisfy(\.isWhitespace) {
                    out.append(body.joined(separator: "\n"))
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
                open = (first, run)
            }
        }
        if open != nil, !body.isEmpty { out.append(body.joined(separator: "\n")) }
        return out
    }
}
