import Foundation

/// The "Architecture references" section code appends to a written task's description, beside
/// "Fidelity references" (`FidelityReferences`): the `fd-arch` entry keys the task implements, so
/// whoever picks the task up from `br` sees them. The same section is how a written task's refs
/// read back (`refs(in:)`), without a field `br` does not have.
///
/// The inspector does not use this: it reads `TaskSet.Node.archRefs`, from the change set.
public enum ArchReferences {
    public static let heading = "Architecture references (the plan's architecture entries this task implements):"

    /// `description` unchanged when there is nothing to cite.
    public static func appending(to description: String, refs: [String]?) -> String {
        guard let refs, !refs.isEmpty else { return description }
        let sep = description.isEmpty ? "" : "\n\n"
        return description + sep + ([heading] + refs.map { "- `\($0)`" }).joined(separator: "\n")
    }

    /// The keys in the section `appending` wrote; empty when there is none.
    public static func refs(in description: String) -> [String] {
        var out: [String] = []
        var inSection = false
        for line in description.components(separatedBy: "\n") {
            if line == heading { inSection = true; continue }
            guard inSection else { continue }
            guard line.hasPrefix("- `"), line.hasSuffix("`"), line.count > 4 else { break }
            out.append(String(line.dropFirst(3).dropLast()))
        }
        return out
    }
}
