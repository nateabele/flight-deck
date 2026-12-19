import Foundation

/// One part of the plan, as the stage shows it.
public struct PlanSection: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case what, who, first, later, cost
        /// Text of the brief that is in none of the five. Shown like the rest, because approving the
        /// plan approves the whole file.
        case other
    }

    public let id: String
    public let kind: Kind
    /// What to call it on the stage: "What it is", and the brief's own heading for `.other`.
    public let title: String
    /// The brief's own words, unrendered. Empty while nobody has said anything about it.
    public let text: String
    public var isEmpty: Bool { text.isEmpty }

    public init(kind: Kind, title: String? = nil, text: String = "", id: String? = nil) {
        self.kind = kind
        self.title = title ?? kind.title
        self.text = text
        self.id = id ?? kind.rawValue
    }
}

extension PlanSection.Kind {
    public var title: String {
        switch self {
        case .what: "What it is"
        case .who: "Who it’s for"
        case .first: "In the first version"
        case .later: "Not yet"
        case .cost: "What it costs"
        case .other: "Also in the plan"
        }
    }

    /// What agents call each section, as `Plan.normalized` gives it. `guide-start` names its own
    /// "Product", "Scope" and "Cost".
    fileprivate static let names: [String: PlanSection.Kind] = {
        let names: [PlanSection.Kind: [String]] = [
            .what: ["what it is", "what is it", "what", "product", "the product", "the idea", "what you're making", "what we're making"],
            .who: ["who it's for", "who its for", "who it is for", "who is it for", "who", "audience", "users", "who uses it"],
            .first: ["in the first version", "the first version", "first version", "scope", "in scope", "now", "version 1", "v1"],
            .later: ["not yet", "later", "not now", "out of scope", "not in the first version"],
            .cost: ["what it costs", "what it will cost", "cost", "costs", "price", "budget"],
        ]
        return Dictionary(uniqueKeysWithValues: names.flatMap { kind, all in all.map { ($0, kind) } })
    }()
}

/// The direction brief read for the stage.
///
/// Lenient about how an agent writes a heading, and it loses nothing: every line of the brief ends up in
/// the name or in a section, since the person approves the file and not only what was recognised.
public struct Plan: Equatable, Sendable {
    /// The product's name, from the brief's first heading. Nil until it has one.
    public var name: String?
    /// Always the five, in order, and then whatever else the brief holds.
    public var sections: [PlanSection]
    /// Whether something is written under each of the five.
    public var isComplete: Bool { sections.allSatisfy { $0.kind == .other || !$0.isEmpty } }

    public init(name: String? = nil, sections: [PlanSection]) {
        self.name = name
        self.sections = sections
    }

    private static let five = PlanSection.Kind.allCases.filter { $0 != .other }
    public static let empty = Plan(sections: five.map { PlanSection(kind: $0) })

    // MARK: Reading

    /// Where the lines being read belong: one of the five, or a heading of the brief's own.
    private enum Place: Hashable { case known(PlanSection.Kind), own(String) }

    private struct Heading {
        /// 1 to 6 for `#` marks. Nil for a bold or plain line, which only counts when it names one of the five.
        var level: Int?
        var title: String
        /// What follows the title on its own line.
        var rest = ""
    }

    public init(markdown: String) {
        var name: String?
        var order: [Place] = [], bodies: [Place: [String]] = [:]
        var place = Place.own(PlanSection.Kind.other.title), level: Int?
        var fenced = false
        func open(_ next: Place, _ nextLevel: Int?, _ rest: String) {
            place = next
            level = nextLevel
            // A second part of the same name goes on from the first.
            if let body = bodies[next] { bodies[next] = body.reversed().drop { $0.allSatisfy(\.isWhitespace) }.reversed() + [""] } else { order.append(next) }
            if !rest.isEmpty || bodies[next] == nil { bodies[next, default: []].append(rest) }
        }
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var at = 0
        while at < lines.count {
            let line = lines[at], next = at + 1 < lines.count ? lines[at + 1] : ""
            at += 1
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { fenced.toggle() }
            if !fenced, let heading = Self.heading(line, next: next, inMarked: level != nil) {
                if heading.level == 1 || heading.level == 2, !line.contains("#"), Self.isUnderline(next) { at += 1 }
                if let kind = PlanSection.Kind.names[Self.normalized(heading.title)] {
                    open(.known(kind), heading.level, heading.rest)
                    continue
                }
                if let own = heading.level, level.map({ own <= $0 }) ?? true {
                    let isGeneric = Self.genericNames.contains(Self.normalized(heading.title))
                    let title = Self.plain(isGeneric ? heading.rest : heading.title + (heading.rest.isEmpty ? "" : ": " + heading.rest))
                    if own == 1, name == nil {
                        name = title.isEmpty ? nil : title
                        place = .own(PlanSection.Kind.other.title)
                        level = nil
                    } else { open(.own(title.isEmpty ? Self.plain(heading.title) : title), own, "") }
                    continue
                }
            }
            if bodies[place] == nil {
                if line.allSatisfy(\.isWhitespace) { continue }
                order.append(place)
            }
            bodies[place, default: []].append(line)
        }
        func text(_ place: Place) -> String {
            (bodies[place] ?? []).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        self.name = name
        sections = Self.five.map { kind in
            let text = text(.known(kind))
            return PlanSection(kind: kind, text: Self.placeholders.contains(Self.normalized(text)) || !text.contains(where: Self.isWord) ? "" : text)
        } + order.compactMap {
            guard case .own(let title) = $0 else { return nil }
            return PlanSection(kind: .other, title: title, text: text($0), id: "other:" + title)
        }
    }

    /// A brief's title that names the file and not the product.
    private static let genericNames: Set<String> = ["direction", "direction brief", "the direction", "brief", "plan", "the plan", "flight plan"]
    /// What an agent leaves where nobody has answered yet.
    private static let placeholders: Set<String> = ["tbd", "todo", "to be decided", "not decided yet", "not known yet"]

    private static func heading(_ line: String, next: String, inMarked: Bool) -> Heading? {
        let text = line.trimmingCharacters(in: .whitespaces)
        func named(_ title: some StringProtocol) -> Bool { PlanSection.Kind.names[normalized(title)] != nil }
        /// `title`, or the part of it before a colon when that is what names something.
        func split(_ title: String, _ level: Int?) -> Heading {
            if !named(title), let colon = title.firstIndex(of: ":") {
                let before = title[..<colon], rest = title[title.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " *_"))
                if named(before) || genericNames.contains(normalized(before)) { return Heading(level: level, title: String(before), rest: rest) }
            }
            return Heading(level: level, title: title)
        }
        let marks = text.prefix { $0 == "#" }.count
        if (1...6).contains(marks) {
            let title = text.dropFirst(marks).trimmingCharacters(in: CharacterSet(charactersIn: " #"))
            let heading = split(title, marks)
            return text.dropFirst(marks).first == " " || named(heading.title) ? heading : nil
        }
        if isUnderline(next), !text.isEmpty, next.contains("=") || named(text) { return split(text, next.contains("=") ? 1 : 2) }
        // `**Who it's for:** regulars`, in a list or not.
        let item = text[(text.range(of: #"^([-*+]|\d+[.)])\s+"#, options: .regularExpression)?.upperBound ?? text.startIndex)...]
        for mark in ["**", "__"] where item.hasPrefix(mark) {
            let inner = item.dropFirst(2)
            guard let end = inner.range(of: mark), named(inner[..<end.lowerBound]) else { continue }
            let rest = inner[end.upperBound...].drop { ":. ".contains($0) }
            return Heading(level: nil, title: String(inner[..<end.lowerBound]), rest: String(rest))
        }
        // A plain line, unless the section it is in has a heading with marks: there "Cost: $5" is text.
        guard !inMarked, text.first?.isLetter == true, let colon = text.firstIndex(of: ":"), named(text[..<colon]) else { return nil }
        return Heading(level: nil, title: String(text[..<colon]), rest: text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces))
    }

    private static func isUnderline(_ line: String) -> Bool {
        let text = line.trimmingCharacters(in: .whitespaces)
        return text.count >= 3 && (text.allSatisfy { $0 == "=" } || text.allSatisfy { $0 == "-" })
    }

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character.unicodeScalars.contains { $0.properties.isEmojiPresentation } }

    private static func plain(_ title: some StringProtocol) -> String {
        title.trimmingCharacters(in: CharacterSet(charactersIn: " *_`"))
    }

    /// A heading's words alone: no numbering, emphasis, emoji, case, or remark in brackets.
    private static func normalized(_ title: some StringProtocol) -> String {
        var words = title.lowercased().replacingOccurrences(of: "’", with: "'")
        if let bracket = words.firstIndex(of: "("), bracket > words.startIndex { words = String(words[..<bracket]) }
        let start = words.drop { !$0.isLetter }
        let end = start.lastIndex { $0.isLetter || $0.isNumber }
        return end.map { start[...$0].split(whereSeparator: \.isWhitespace).joined(separator: " ") } ?? ""
    }

    // MARK: Comparing

    /// A part that is not what it was. `text` is empty on the side that does not have it.
    public struct Change: Identifiable, Equatable, Sendable {
        public let before: PlanSection, after: PlanSection
        public var id: String { after.id }
        public init(before: PlanSection, after: PlanSection) {
            self.before = before
            self.after = after
        }
    }

    public static func changes(from old: Plan, to new: Plan) -> [Change] {
        func parts(_ plan: Plan) -> [PlanSection] {
            [PlanSection(kind: .other, title: "Name", text: plan.name ?? "", id: "name")] + plan.sections
        }
        let before = parts(old), after = parts(new)
        let removed = before.filter { part in !after.contains { $0.id == part.id } }
        func blank(_ part: PlanSection) -> PlanSection { PlanSection(kind: part.kind, title: part.title, id: part.id) }
        return after.map { part in Change(before: before.first { $0.id == part.id } ?? blank(part), after: part) }.filter { $0.before != $0.after }
            + removed.map { Change(before: $0, after: blank($0)) }
    }
}
