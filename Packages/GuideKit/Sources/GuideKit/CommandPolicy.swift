import Foundation

public enum PolicyDecision: Equatable, Sendable { case allow, deny(String) }

/// The rails every guided agent keeps, workers included: commands a person who cannot read a
/// diff would never knowingly approve. Each deny names the safe way, so the agent changes course
/// instead of retrying the same call.
///
/// This list is deliberately minimal. Plan 6 grows it from each stack's `checks.toml`.
public enum CommandPolicy {
    /// `summary` is the command (Bash) or the path (Edit, Write, Read). The match is
    /// case-insensitive, so `GIT PUSH --FORCE` is no way around it.
    public static func decide(tool: String?, summary: String?) -> PolicyDecision {
        guard let summary, !summary.isEmpty else { return .allow }
        for rule in rules where rule.pattern.firstMatch(in: summary, range: NSRange(summary.startIndex..., in: summary)) != nil {
            return .deny(rule.reason)
        }
        return .allow
    }

    private struct Rule {
        let pattern: NSRegularExpression
        let reason: String
        init(_ pattern: String, _ reason: String) {
            // The patterns are literals below; a failure here is a programming error caught by the tests.
            self.pattern = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            self.reason = reason
        }
    }

    private static let rules: [Rule] = [
        Rule(#"\bgit\s+push\b.*(\s-f\b|\s--force(-with-lease)?\b)"#,
             "Force-pushing is off in guided projects: push a new commit instead."),
        Rule(#"--no-verify\b"#,
             "Skipping hooks is off in guided projects: fix what the hook reports, then commit again without --no-verify."),
        // A flag token holding both r and f, then a target that is the root or the home directory itself.
        Rule(#"\brm\s+(-\S+\s+)*-(?=\w*r)(?=\w*f)\w+\s+(-\S+\s+)*(/|~|\$HOME|"\$HOME")/?\*?(\s|$)"#,
             "Deleting the root or home folder is off in guided projects: delete the specific folder you built instead."),
        Rule(#"/\.ssh/"#,
             "SSH keys are off limits in guided projects: ask for a deploy key through `flightdeck need raise --kind handoff` instead."),
        Rule(#"\bsecurity\s+(find-generic-password|dump-keychain)\b"#,
             "Reading the keychain is off in guided projects: use the project's own secret store, or raise a handoff with `flightdeck need raise --kind handoff`."),
        Rule(#"\b(curl|wget)\b[^|]*\|\s*(sudo\s+)?(ba)?sh\b"#,
             "Piping a download into a shell is off in guided projects: download the script to a file, read it, then run it."),
    ]
}
