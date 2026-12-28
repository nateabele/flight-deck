import Foundation

/// The entry keys of a plan's `fd-arch` blocks: what a task may cite in `archRefs` (spec
/// `2026-11-12-plan-architecture-view-design.md` §2, §5).
///
/// **This is a deliberate, small copy of FleetKit's `ArchOutline` key rule and `ArchBlock` fence
/// rule**, which the viewer uses. IntakeKit cannot import FleetKit, and the keys are all the
/// validator needs, so this reads only what the key rule reads: indentation, marks, comments,
/// the `params:`/`calls:`/`returns:` lines, kind keywords, and moves. `ArchOutlineCrossCheckTests`
/// (hosted, so it sees both) pins the two to the same keys on the mockup's sample block and the
/// edge cases, so they cannot drift.
public enum PlanArchKeys {
    /// Every key in every `fd-arch` block of `plan` (a fence that is never closed runs to the end
    /// of the plan, as the editor draws it). Empty, never nil, for a plan with no block.
    public static func keys(in plan: String) -> Set<String> {
        blockBodies(in: plan).reduce(into: Set<String>()) { $0.formUnion(keys(inBlock: $1)) }
    }

    /// Whether a fence's info string makes it an architecture block: its first word is `fd-arch`.
    public static func isArchInfo(_ info: String) -> Bool {
        info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first == "fd-arch"
    }

    /// The body of each `fd-arch` block, in order. Fence rules are the editor's (`PlanVisualFence`'s).
    static func blockBodies(in plan: String) -> [String] {
        // Swift's own `components`, which Linux has, does not split a CRLF at its "\n": the two are one Character.
        let lines = plan.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var out: [String] = []
        var i = 0
        while i < lines.count {
            guard let open = PlanVisualFence.fenceOpen(lines[i]) else { i += 1; continue }
            var j = i + 1
            while j < lines.count, !PlanVisualFence.isClose(lines[j], of: open) { j += 1 }
            if isArchInfo(open.info) { out.append(lines[(i + 1)..<j].joined(separator: "\n")) }
            i = j + 1
        }
        return out
    }

    private static let keywords: Set<String> = ["class", "struct", "enum", "interface", "protocol", "type", "func", "function", "method",
                                               "init", "const", "let", "var", "field", "case", "extension", "trait", "impl"]
    private static let typeKeywords: Set<String> = ["class", "struct", "enum", "interface", "protocol", "type", "extension", "trait", "impl"]

    private enum Role { case root, package, module, symbol, params, calls, returns, plain }
    private struct Frame {
        var indent: Int
        var role: Role
        /// The nearest enclosing module's path, and the nearest enclosing type's qualified name.
        var module: String?
        var owner: String?
        /// For a package: its path, which its direct children (the modules) are keyed under.
        var package: String?
    }

    /// Past this depth a line stays a leaf (`ArchOutline.maxDepth`'s rule, so both copies nest alike).
    private static let maxDepth = 64

    /// The keys of one block's text.
    static func keys(inBlock text: String) -> Set<String> {
        var keys = Set<String>()
        var stack = [Frame(indent: -1, role: .root, module: nil, owner: nil, package: nil)]
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var indent = 0
            var body = Substring(line)
            while let c = body.first, c == " " || c == "\t" { indent += c == "\t" ? 4 : 1; body = body.dropFirst() }
            var s = body.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { continue }
            var moved = false
            if s.count >= 2, s[s.startIndex] == "+" || s[s.startIndex] == "-" || s[s.startIndex] == "*" || s[s.startIndex] == ">",
               s[s.index(after: s.startIndex)] == " " {
                moved = s[s.startIndex] == ">"
                s = s.dropFirst(2).trimmingCharacters(in: .whitespaces)
            }
            if let cut = [" \u{2014} ", " -- "].compactMap({ s.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
                s = s[..<cut.lowerBound].trimmingCharacters(in: .whitespaces)
            }
            while stack.count > 1, stack[stack.count - 1].indent >= indent { stack.removeLast() }
            let parent = stack[stack.count - 1]
            var frame = Frame(indent: indent, role: .plain, module: parent.module, owner: parent.owner, package: nil)

            if parent.role != .root, parent.role != .params, parent.role != .calls,
               s == "params:" || s == "calls:" || (s.hasPrefix("returns:") && !s.dropFirst(8).trimmingCharacters(in: .whitespaces).isEmpty) {
                if s == "returns:" || s.hasPrefix("returns:") {
                    // Nothing sits under a `returns:` line: what is indented under one belongs to its
                    // function, so the frame stands in for the parent it was written under.
                    frame = parent
                    frame.indent = indent
                } else {
                    frame.role = s == "params:" ? .params : .calls
                }
                if stack.count < maxDepth { stack.append(frame) }
                continue
            }

            let word = String(s.prefix { $0 != " " })
            var text = s
            let role: Role
            if keywords.contains(word) {
                role = .symbol
                text = String(s.dropFirst(word.count)).trimmingCharacters(in: .whitespaces)
            } else if parent.role == .root {
                role = isFilePath(moved ? splitArrow(s)?.new ?? s : s) ? .module : .package
            } else if parent.role == .package {
                role = .module
            } else {
                role = .plain
            }
            // A moved entry is named by its new side.
            let named = moved ? splitArrow(text)?.new ?? text : text
            frame.role = role
            switch role {
            case .package:
                if !named.isEmpty { keys.insert(named); frame.package = named }
            case .module:
                if !named.isEmpty {
                    let key = parent.package.map { join($0, named) } ?? named
                    keys.insert(key); frame.module = key; frame.owner = nil
                }
            case .symbol:
                let ident = String(named.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" || $0 == "." })
                if let module = parent.module, !ident.isEmpty {
                    let name = parent.owner.map { ident.hasPrefix($0 + ".") ? ident : $0 + "." + ident } ?? ident
                    keys.insert(module + "#" + name)
                    if typeKeywords.contains(word) { frame.owner = name }
                }
            default: break
            }
            if stack.count < maxDepth { stack.append(frame) }
        }
        return keys
    }

    /// `package` + `/` + `path`, with the slashes at the join collapsed to one.
    private static func join(_ package: String, _ path: String) -> String {
        let head = package.reversed().drop { $0 == "/" }.reversed()
        let tail = path.drop { $0 == "/" }
        if head.isEmpty { return String(tail) }
        return tail.isEmpty ? String(head) : String(head) + "/" + tail
    }

    private static func splitArrow(_ s: String) -> (old: String, new: String)? {
        guard let cut = s.range(of: " \u{2192} ") ?? s.range(of: " -> ") else { return nil }
        return (String(s[..<cut.lowerBound]).trimmingCharacters(in: .whitespaces),
                String(s[cut.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    private static func isFilePath(_ path: String) -> Bool {
        let last = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = last.lastIndex(of: "."), dot != last.startIndex else { return false }
        return last.index(after: dot) != last.endIndex
    }
}
