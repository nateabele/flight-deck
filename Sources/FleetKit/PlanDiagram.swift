import Foundation

/// A diagram written inline in a plan as a fenced block (```` ```mermaid ````), which both apps draw
/// in place as a card, the way they draw an `fd-arch` block (`ArchBlock`). The Mac's `MarkdownStyler`
/// and the phone's plan reader decide which fences are diagrams here, so the two cannot disagree.
///
/// Agents write these on their own: 19 fences across the intakes on 2026-11-25, all Mermaid
/// (state diagrams, sequence diagrams, flowcharts). An `fd-visual` block is a stored visual with
/// revisions and threads; this is the plan's own text, drawn as it stands.
public struct PlanDiagram: Equatable, Sendable {
    public enum Language: String, Sendable { case mermaid }

    public var language: Language
    /// The text between the fences, as Mermaid reads it.
    public var source: String

    public init(language: Language, source: String) {
        self.language = language
        self.source = source
    }

    /// The diagram language a fence's info string names (its first word, any case), or nil for
    /// every other fence.
    public static func language(info: String) -> Language? {
        guard let word = info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
        return Language(rawValue: word.lowercased())
    }

    /// The source as it is drawn. Mermaid ends a statement at `;`, so a label agents write as prose
    /// ("checked Batch held; no move") split into a stray state, or failed to parse in a sequence
    /// diagram (the Quarry H2a plan, 2026-11-25). A `;` in a label, the text after a line's first
    /// `:`, becomes Mermaid's entity `#59;`, which it draws as `;`. The plan's text is unchanged.
    public var drawable: String {
        guard source.contains(";") else { return source }
        return source.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let colon = line.firstIndex(of: ":"), line[colon...].contains(";") else { return String(line) }
            return String(line[...colon]) + line[line.index(after: colon)...].replacingOccurrences(of: ";", with: "#59;")
        }.joined(separator: "\n")
    }

    // MARK: - What the card's header says

    /// The diagram's type, from its first meaningful line: "State diagram", "Sequence diagram",
    /// "Flowchart". "Diagram" for a type this does not name, or an empty fence.
    public var title: String {
        guard let keyword = Self.keyword(source) else { return "Diagram" }
        return Self.titles.first { keyword.hasPrefix($0.key) }?.value ?? "Diagram"
    }

    /// An SF Symbol for the type, the way the arch card's header carries one.
    public var symbol: String {
        switch Self.keyword(source).flatMap({ k in Self.titles.keys.first { k.hasPrefix($0) } }) {
        case "stateDiagram": "circle.hexagongrid"
        case "sequenceDiagram": "arrow.left.arrow.right"
        case "flowchart", "graph": "point.3.connected.trianglepath.dotted"
        case "classDiagram", "erDiagram": "square.grid.3x1.below.line.grid.1x2"
        case "gantt", "timeline": "chart.bar.xaxis"
        default: "scribble.variable"
        }
    }

    /// What is in it, for the header: "8 states · 15 transitions", "6 participants · 18 messages",
    /// "9 nodes · 11 links". nil for a type it does not count.
    public var tally: String? {
        switch Self.keyword(source).flatMap({ k in Self.titles.keys.first { k.hasPrefix($0) } }) {
        case "stateDiagram": return Self.stateTally(source)
        case "sequenceDiagram": return Self.sequenceTally(source)
        case "flowchart", "graph": return Self.flowTally(source)
        default: return nil
        }
    }

    private static let titles: [String: String] = [
        "stateDiagram": "State diagram", "sequenceDiagram": "Sequence diagram", "flowchart": "Flowchart",
        "graph": "Flowchart", "classDiagram": "Class diagram", "erDiagram": "Entity diagram", "gantt": "Gantt chart",
        "timeline": "Timeline", "journey": "User journey", "mindmap": "Mind map", "pie": "Pie chart",
        "gitGraph": "Git graph", "quadrantChart": "Quadrant chart", "requirementDiagram": "Requirement diagram",
        "C4Context": "C4 diagram", "xychart": "Chart", "block": "Block diagram", "sankey": "Sankey diagram",
    ]

    /// The first word of the first line that is not blank, a comment (`%%`) or front matter.
    private static func keyword(_ source: String) -> String? {
        var inFrontMatter = false
        for raw in source.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "---" { inFrontMatter.toggle(); continue }
            if inFrontMatter || line.isEmpty || line.hasPrefix("%%") { continue }
            return line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)
        }
        return nil
    }

    private static func lines(_ source: String) -> [String] {
        source.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
    }

    private static func plural(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }

    /// States are the names either side of a `-->`, and those a `state` line declares, without
    /// `[*]`; a note's lines are not states.
    private static func stateTally(_ source: String) -> String? {
        var states = Set<String>(), transitions = 0, inNote = false
        for line in lines(source).dropFirst() {
            if line.hasPrefix("note ") { inNote = !line.contains(":"); continue }
            if inNote { if line == "end note" { inNote = false }; continue }
            if let arrow = line.range(of: "-->") {
                transitions += 1
                let from = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                let rest = line[arrow.upperBound...]
                let to = (rest.split(separator: ":", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
                for s in [from, to] where !s.isEmpty && s != "[*]" { states.insert(s) }
            } else if line.hasPrefix("state ") {
                let rest = line.dropFirst(6)
                let name = rest.range(of: " as ").map { String(rest[$0.upperBound...]) } ?? String(rest)
                let trimmed = name.split(whereSeparator: { $0 == " " || $0 == "{" }).first.map(String.init) ?? ""
                if !trimmed.isEmpty, !trimmed.hasPrefix("\"") { states.insert(trimmed) }
            }
        }
        guard transitions > 0 else { return nil }
        return plural(states.count, "state", "states") + " · " + plural(transitions, "transition", "transitions")
    }

    private static let messageArrows = ["-->>", "->>", "--x", "-x", "--)", "-)", "-->", "->"]

    private static func sequenceTally(_ source: String) -> String? {
        var participants = Set<String>(), messages = 0
        for line in lines(source).dropFirst() {
            if line.hasPrefix("participant ") || line.hasPrefix("actor ") {
                let rest = line.split(separator: " ", maxSplits: 1).dropFirst().first ?? ""
                if let name = rest.split(separator: " ").first { participants.insert(String(name)) }
                continue
            }
            guard !line.lowercased().hasPrefix("note "), let arrow = messageArrows.lazy.compactMap({ line.range(of: $0) }).first
            else { continue }
            messages += 1
            let from = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            let to = (line[arrow.upperBound...].split(separator: ":", maxSplits: 1).first ?? "")
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "+-")))
            for p in [from, to] where !p.isEmpty { participants.insert(p) }
        }
        guard messages > 0 else { return nil }
        return plural(participants.count, "participant", "participants") + " · " + plural(messages, "message", "messages")
    }

    /// Links are lines with an edge (`-->`, `---`, `-.->`, `==>`); nodes are the ids either side.
    private static func flowTally(_ source: String) -> String? {
        var nodes = Set<String>(), links = 0
        // A labelled link (`-- No -->`, `-. maybe .->`) first, so its label is not read as a node.
        let edge = try? NSRegularExpression(pattern: #"\s*(?:--\s[^->]*?\s-->|-\.\s?[^.>]*?\s?\.->|<?[-=.]{2,}>?)(?:\|[^|]*\|)?\s*"#)
        for line in lines(source).dropFirst() where !line.hasPrefix("subgraph") && line != "end" && !line.hasPrefix("classDef")
            && !line.hasPrefix("class ") && !line.hasPrefix("style ") && !line.hasPrefix("click ") {
            let ns = line as NSString
            let matches = edge?.matches(in: line, range: NSRange(location: 0, length: ns.length)) ?? []
            guard !matches.isEmpty else { continue }
            links += matches.count
            var cut = 0
            for m in matches + [nil] {
                let end = m?.range.location ?? ns.length
                let piece = ns.substring(with: NSRange(location: cut, length: end - cut))
                if let id = piece.trimmingCharacters(in: .whitespaces).prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }).nilIfEmpty {
                    nodes.insert(String(id))
                }
                if let m { cut = NSMaxRange(m.range) }
            }
        }
        guard links > 0 else { return nil }
        return plural(nodes.count, "node", "nodes") + " · " + plural(links, "link", "links")
    }
}

private extension Substring {
    var nilIfEmpty: Substring? { isEmpty ? nil : self }
}
