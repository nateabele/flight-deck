import Foundation

/// Where a lane lives. Pure strings: nothing here touches the disk.
public enum LaneNames {
    static let slugLimit = 32

    /// At most 32 characters of `[a-z0-9-]`, never starting or ending with `-`. Accents fold
    /// to their base letter so "über" stays readable; "intake" stands in when nothing is left.
    public static func slug(_ title: String) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var out = ""
        var pendingDash = false
        for scalar in folded.unicodeScalars {
            let isWord = (scalar.value >= 0x61 && scalar.value <= 0x7A) || (scalar.value >= 0x30 && scalar.value <= 0x39)
            if isWord {
                if pendingDash && !out.isEmpty { out.append("-") }
                pendingDash = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
        }
        // Cut last, then trim: the cut can land just after a dash.
        var cut = String(out.prefix(slugLimit))
        while cut.hasSuffix("-") { cut.removeLast() }
        return cut.isEmpty ? "intake" : cut
    }

    /// The title alone is not unique, so the intake's first 8 hex digits join it.
    static func tail(_ title: String, _ intake: UUID) -> String {
        let id8 = String(intake.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        return "\(slug(title))-\(id8)"
    }

    public static func branch(title: String, intake: UUID) -> String { "fc/\(tail(title, intake))" }

    /// `<repo-parent>/<repo-name>.fc/<slug>-<id8>`, a sibling of the checkout so no lane sits
    /// inside the tree it branches from.
    public static func worktree(checkout: String, title: String, intake: UUID) -> String {
        "\(root(checkout))/\(tail(title, intake))"
    }

    public static func landing(checkout: String) -> String { "\(root(checkout))/_landing" }

    /// Whether Flight Deck made this worktree: a lane, or the landing one.
    public static func isOwn(worktree: String, branch: String?) -> Bool {
        branch?.hasPrefix("fc/") == true || (worktree as NSString).deletingLastPathComponent.hasSuffix(".fc")
    }

    private static func root(_ checkout: String) -> String {
        var path = checkout
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path + ".fc"
    }
}
