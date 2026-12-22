import Foundation

/// The field rules `br` (beads_rust 0.6.0) enforces on `create` and `update`, so a plan is held
/// to them before release instead of discovering them at step 2 of 120.
///
/// Every rule here was read off a live `br create --dry-run --json` on 2026-12-22, after release of
/// the "Multi-Line Expression Templates" plan created one task and then stopped: 38 of its 52 new
/// tasks carried `mlt/editor` or `mlt/render`, and br answers a `/` in a label with exit 4
/// (`label: invalid characters (only alphanumeric, hyphen, underscore, colon allowed)`). What br
/// accepts and these rules therefore allow, measured the same way: any type name up to 50
/// characters (`task`, `bug`, `chore`, a custom one), any description length, a label of `:` or
/// digits alone, a title of 500 characters counted as characters (250 `é` passes).
public enum BeadFieldRules {
    /// br: `title: exceeds 500 characters`. Characters, not bytes.
    public static let maxTitleLength = 500
    /// br: `label: exceeds 50 characters`.
    public static let maxLabelLength = 50
    /// br: `issue_type: custom issue type exceeds 50 characters`.
    public static let maxTypeLength = 50
    /// br: `Priority must be 0-4, got: 5`.
    public static let priorityRange = 0...4

    /// What br allows in a label: ASCII letters and digits, `-`, `_` and `:`. "Alphanumeric" in
    /// br's message is ASCII only: `é` is refused.
    public static func isLabelCharacter(_ c: Character) -> Bool {
        guard c.isASCII, let scalar = c.unicodeScalars.first else { return false }
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "-", "_", ":": return true
        default: return false
        }
    }

    /// Why br would refuse `label`, in the human's words; nil when it accepts it. An empty label
    /// is a problem here although br drops it: Flight Deck joins labels with `,` and an empty one
    /// is never what a person meant.
    public static func labelProblem(_ label: String) -> String? {
        if label.isEmpty { return "a label can't be empty" }
        if let bad = label.first(where: { !isLabelCharacter($0) }) {
            let shown = bad == " " ? "a space" : "\u{201C}\(bad)\u{201D}"
            return "the label \u{201C}\(label)\u{201D} contains \(shown); a label may use only letters, digits, -, _ and : (for example \u{201C}\(normalizedLabel(label) ?? "area-name")\u{201D})"
        }
        if label.count > maxLabelLength {
            return "the label \u{201C}\(label)\u{201D} is \(label.count) characters long; the task tracker allows \(maxLabelLength)"
        }
        return nil
    }

    /// `label` as br will take it: each run of characters br refuses becomes one `-`, a `-` at
    /// either end is trimmed, and the result is cut to `maxLabelLength`. Nil when nothing is left.
    /// `mlt/editor` → `mlt-editor`, `UI polish` → `UI-polish`. Case is kept: br keeps it too.
    public static func normalizedLabel(_ label: String) -> String? {
        var out = ""
        var pendingDash = false
        for c in label {
            if isLabelCharacter(c) {
                if pendingDash, !out.isEmpty, out.last != "-", c != "-" { out.append("-") }
                pendingDash = false
                out.append(c)
            } else {
                pendingDash = true
            }
        }
        var trimmed = Substring(out)
        while trimmed.first == "-" { trimmed = trimmed.dropFirst() }
        trimmed = trimmed.prefix(maxLabelLength)
        while trimmed.last == "-" { trimmed = trimmed.dropLast() }
        return trimmed.isEmpty ? nil : String(trimmed)
    }

    /// `labels` normalized, without duplicates, in their first order.
    public static func normalizedLabels(_ labels: [String]) -> [String] {
        var seen = Set<String>()
        return labels.compactMap(normalizedLabel).filter { seen.insert($0).inserted }
    }

    public static func titleProblem(_ title: String) -> String? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "a task needs a title" }
        if title.count > maxTitleLength {
            return "a title is \(title.count) characters long; the task tracker allows \(maxTitleLength)"
        }
        return nil
    }

    public static func priorityProblem(_ priority: Int) -> String? {
        priorityRange.contains(priority) ? nil
            : "priority \(priority) is out of range; the task tracker takes \(priorityRange.lowerBound) to \(priorityRange.upperBound)"
    }

    public static func typeProblem(_ type: String) -> String? {
        if type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "a task needs a type, such as task" }
        if type.count > maxTypeLength {
            return "the type \u{201C}\(type.prefix(20))\u{2026}\u{201D} is \(type.count) characters long; the task tracker allows \(maxTypeLength)"
        }
        return nil
    }

    public static func estimateProblem(_ minutes: Int) -> String? {
        minutes >= 0 ? nil : "an estimate of \(minutes) minutes is negative"
    }

    /// `[flag, value]`, or `["--long=value"]` when `value` starts with `-`. br's argument parser
    /// reads a separate `-…` value as an option: `--description "- item"` fails with "a value is
    /// required for '--description'", and a markdown list is the most common description there is.
    /// Only then, so every other argv keeps the shape its tests and br's docs show.
    public static func option(_ flag: String, _ value: String) -> [String] {
        guard value.hasPrefix("-") else { return [flag, value] }
        let long = ["-t": "--type", "-l": "--labels", "-p": "--priority", "-e": "--estimate"][flag] ?? flag
        return ["\(long)=\(value)"]
    }

    /// One field br would refuse, on one op.
    public struct Problem: Equatable, Sendable {
        /// The op's index in the change set checked.
        public var op: Int
        /// The op's task title, or its id for an edit, so a person can find it.
        public var task: String
        public var field: String
        public var reason: String
        public init(op: Int, task: String, field: String, reason: String) {
            self.op = op; self.task = task; self.field = field; self.reason = reason
        }
        /// "“Add the editor”: the label “mlt/editor” contains “/”; …"
        public var message: String { "\u{201C}\(task)\u{201D}: \(reason)" }
    }

    /// Every field of every op that br would refuse. Release runs this before its first write, so
    /// a plan that would stop partway never starts (`IntakeService.runRelease`).
    public static func problems(in cs: ChangeSet) -> [Problem] { problems(in: cs.ops) }

    public static func problems(in ops: [ChangeOp]) -> [Problem] {
        var out: [Problem] = []
        for (i, op) in ops.enumerated() {
            func add(_ task: String, _ field: String, _ reason: String?) {
                if let reason { out.append(Problem(op: i, task: task, field: field, reason: reason)) }
            }
            switch op {
            case .createBead(let b):
                let name = b.title.isEmpty ? b.tempId : b.title
                add(name, "title", titleProblem(b.title))
                add(name, "type", typeProblem(b.type))
                add(name, "priority", priorityProblem(b.priority))
                if let m = b.estimateMinutes { add(name, "estimate", estimateProblem(m)) }
                for label in b.labels + (b.need?.labels ?? []) { add(name, "labels", labelProblem(label)) }
            case .followUp(let tempId, _, let title, _, _, let minutes):
                let name = title.isEmpty ? tempId : title
                add(name, "title", titleProblem(title))
                if let minutes { add(name, "estimate", estimateProblem(minutes)) }
            case .editBead(let id, let set, _, _):
                if let title = set.title { add(id, "title", titleProblem(title)) }
                if let p = set.priority { add(id, "priority", priorityProblem(p)) }
                if let m = set.estimateMinutes { add(id, "estimate", estimateProblem(m)) }
            case .addEdge, .reopen:
                break
            }
        }
        return out
    }
}
