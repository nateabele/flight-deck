import Foundation

/// What `fd-guide plan` is given: the plan, a line `---`, and the keys for this reply, one on each line as
/// `Label | What it says | note`.
///
/// One command for all of it, and plain lines in place of JSON, because the person watches it go by: claude
/// shows the first lines of every command, and they were a file's diff and a piece of JSON each turn.
public struct PlanInput: Equatable, Sendable {
    public let markdown: String
    public let keys: [GuideKey]

    public static let maxName = 60

    /// Checked whole before anything is written, so a refusal leaves the plan as it was.
    public init(name: String, text: String) throws {
        let name = try StageRules.line(name, "The plan’s name", max: Self.maxName)
        guard !name.isEmpty else { throw StageRefusal("Give the plan its name, as in `fd-guide plan \"Saturday Bread\"`.") }
        var lines = text.components(separatedBy: .newlines), keys: [GuideKey] = []
        // The last one: a rule can be part of the plan.
        if let rule = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            let given = lines[(rule + 1)...].joined(separator: "\n")
            if !given.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { keys = try Self.keys(in: given) }
            lines.removeSubrange(rule...)
        }
        func trimmed() -> String { lines.joined(separator: "\n").trimmingCharacters(in: .newlines) }
        lines = trimmed().components(separatedBy: "\n")
        if lines[0].hasPrefix("# ") { lines.removeFirst() }
        let plan = trimmed()
        guard !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StageRefusal("Write the plan on the lines after the command.") }
        markdown = "# \(name)\n\n\(plan)\n"
        self.keys = keys
    }

    /// The keys alone, for a reply that changes nothing in the plan.
    public static func keys(in text: String) throws -> [GuideKey] {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let keys = lines.map { $0.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) } }
        guard !keys.isEmpty, keys.allSatisfy({ (2...3).contains($0.count) }) else {
            throw StageRefusal("Write each key on a line of its own: Label | What it says | note.")
        }
        guard case .keys(let checked) = try StageRules.check(.keys(keys.map { GuideKey(label: $0[0], says: $0[1], note: $0.count == 3 ? $0[2] : nil) })) else { return [] }
        return checked
    }
}
