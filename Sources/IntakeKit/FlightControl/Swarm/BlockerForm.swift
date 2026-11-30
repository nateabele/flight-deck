import Foundation

/// The questions a blocked swarm agent asks, as fields a person can answer on the task's card.
///
/// The agent writes it as a fenced `fd-blocked` block of JSON right after its `BLOCKED:` line
/// (`TaskPrompt` says how). A message with a `BLOCKED:` line and no block, or a block that does
/// not parse, still blocks the task: the card then offers only a free-text reply.
public struct BlockerForm: Codable, Equatable, Sendable {
    public var fields: [BlockerField]
    /// The outside input the same block declares, when it does (`parseNeed`).
    public var need: NeedSignal?
    public init(fields: [BlockerField], need: NeedSignal? = nil) { self.fields = fields; self.need = need }

    public static let fenceInfo = "fd-blocked"
    /// Caps on what one agent message can put on a card.
    public static let maxFields = 12
    public static let maxOptions = 10
    public static let maxLabel = 300

    /// The first `fd-blocked` block in `text` that yields at least one usable field; nil when
    /// there is none. Fields that cannot be shown are dropped, not the whole form: an unknown
    /// kind, an empty label, a choice with fewer than two options.
    public static func parse(in text: String) -> BlockerForm? {
        for body in fenceBodies(in: text) {
            guard let data = body.data(using: .utf8),
                  let raw = try? JSONDecoder().decode(RawForm.self, from: data) else { continue }
            var used = Set<String>()
            var fields: [BlockerField] = []
            for (index, field) in (raw.fields ?? []).prefix(maxFields).enumerated() {
                guard let made = field.field(index: index) else { continue }
                var id = made.id
                while used.contains(id) { id += "_" }
                used.insert(id)
                fields.append(BlockerField(id: id, label: made.label, kind: made.kind, options: made.options))
            }
            if !fields.isEmpty { return BlockerForm(fields: fields, need: raw.need?.signal) }
        }
        return nil
    }

    /// Bodies of the fences whose info string is `fd-blocked`, in order. A fence opens with three
    /// or more backticks or tildes and closes with the same character, at least as many.
    static func fenceBodies(in text: String) -> [String] {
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
        // Still open at the end: an agent that stopped after the JSON meant it all the same.
        if open != nil, !body.isEmpty { out.append(body.joined(separator: "\n")) }
        return out
    }

    /// The first `fd-blocked` block in `text` that carries a usable `need` object, fields or not.
    public static func parseNeed(in text: String) -> NeedSignal? {
        for body in fenceBodies(in: text) {
            if let data = body.data(using: .utf8), let raw = try? JSONDecoder().decode(RawForm.self, from: data),
               let need = raw.need?.signal { return need }
        }
        return nil
    }

    private struct RawForm: Decodable {
        var fields: [RawField]?
        var need: RawNeed?
    }

    /// `{"kind":"infra","what":"…","probe":{…}}`. A probe that does not decode is no probe.
    private struct RawNeed: Decodable {
        var kind: String?
        var what: String?
        var probe: NeedProbe?

        private enum CodingKeys: String, CodingKey { case kind, what, probe }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = try? c.decodeIfPresent(String.self, forKey: .kind)
            what = try? c.decodeIfPresent(String.self, forKey: .what)
            probe = (try? c.decodeIfPresent(NeedProbe.self, forKey: .probe)) ?? nil
        }

        var signal: NeedSignal? { NeedSignal.make(kind: kind ?? "", what: what ?? "", probe: probe) }
    }

    private struct RawField: Decodable {
        var id: String?
        var label: String?
        var kind: String?
        var options: [String]?

        func field(index: Int) -> BlockerField? {
            guard let kind = kind.flatMap({ BlockerField.Kind(rawValue: $0) }) else { return nil }
            let label = BlockerForm.oneLine(label ?? "")
            guard !label.isEmpty else { return nil }
            var options: [String] = []
            for option in (self.options ?? []).map(BlockerForm.oneLine) where !option.isEmpty && !options.contains(option) {
                options.append(option)
            }
            options = Array(options.prefix(BlockerForm.maxOptions))
            switch kind {
            case .choice: guard options.count >= 2 else { return nil }
            case .multi: guard !options.isEmpty else { return nil }
            case .check, .text, .longText: options = []
            }
            let id = BlockerForm.oneLine(self.id ?? "")
            return BlockerField(id: id.isEmpty ? "field\(index + 1)" : id, label: String(label.prefix(BlockerForm.maxLabel)),
                                kind: kind, options: options)
        }
    }

    /// Whitespace runs to one space, control characters gone, trimmed.
    static func oneLine(_ s: String) -> String {
        let scalars = s.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) ? " " : Character($0) }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }
}

public struct BlockerField: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// One of `options`: radio buttons.
        case choice
        /// Any of `options`: a checkbox each.
        case multi
        /// One checkbox: something the person confirms, such as "I set the key".
        case check
        /// A short labelled value.
        case text
        /// A labelled text area.
        case longText
    }

    public var id: String
    public var label: String
    public var kind: Kind
    public var options: [String]
    public init(id: String, label: String, kind: Kind, options: [String] = []) {
        self.id = id; self.label = label; self.kind = kind; self.options = options
    }
}

/// What a person put in one field.
public enum BlockerAnswer: Equatable, Sendable {
    case choice(String)
    case multi(Set<String>)
    case check(Bool)
    case text(String)

    var isEmpty: Bool {
        switch self {
        case .choice(let s), .text(let s): s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .multi(let set): set.isEmpty
        case .check(let on): !on
        }
    }
}

/// The message a card sends to the blocked agent's tab, the way a typed prompt goes.
public enum BlockerReply {
    /// Whether there is anything to send: one answered field, or a note.
    public static func hasContent(form: BlockerForm?, answers: [String: BlockerAnswer], note: String) -> Bool {
        !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (form?.fields ?? []).contains { answers[$0.id].map { !$0.isEmpty } ?? false }
    }

    /// "Answers to your BLOCKED: …", a line per field in the form's order (an unanswered field
    /// says so, so the agent never mistakes a skipped question for a no), the note, then what to
    /// do next.
    public static func text(summary: String, form: BlockerForm?, answers: [String: BlockerAnswer], note: String) -> String {
        var parts: [String] = []
        let fields = form?.fields ?? []
        parts.append((fields.isEmpty ? "Reply to your BLOCKED: " : "Answers to your BLOCKED: ") + BlockerForm.oneLine(summary))
        if !fields.isEmpty {
            parts.append(fields.map { "- \($0.label): \(answerText($0, answers[$0.id]))" }.joined(separator: "\n"))
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { parts.append(fields.isEmpty ? trimmed : "Notes:\n" + trimmed) }
        parts.append("Continue the task with this. If you are still blocked, say so again in a new BLOCKED: line.")
        return clean(parts.joined(separator: "\n\n"))
    }

    /// CRLF to LF and every other C0 control but tab dropped, with DEL: what `PromptText`
    /// refuses, which text pasted into the note would otherwise carry.
    static func clean(_ s: String) -> String {
        let normalized = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(normalized.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F)
        }))
    }

    static func answerText(_ field: BlockerField, _ answer: BlockerAnswer?) -> String {
        switch (field.kind, answer) {
        case (.check, .check(let on)?): return on ? "yes" : "no"
        case (.check, _): return "no"
        case (_, .choice(let s)?) where !s.isEmpty: return s
        case (_, .multi(let set)?) where !set.isEmpty: return field.options.filter(set.contains).joined(separator: ", ")
        case (.longText, .text(let s)?) where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return "\n" + s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false)
                .map { "  " + $0 }.joined(separator: "\n")
        case (_, .text(let s)?) where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return BlockerForm.oneLine(s)
        default: return "(no answer)"
        }
    }
}
