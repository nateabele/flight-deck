import Foundation

/// Strips secrets from any text before that text leaves the service. Two are handed to a cloud
/// machine: a Tailscale auth key (`tskey-…`) and the enrollment secret (64 hex characters, and
/// any longer hex run). Both ride in the user-data OpenTofu applies, so a failed apply's
/// diagnostics can quote them, and a boot console can echo them; unredacted, they would land in
/// `infra.json`, a notification, the control socket and the CLI's stderr. The rest are the
/// credential shapes a need probe's output can echo: API keys (`sk-…`), GitHub tokens, AWS
/// access key ids and secret keys, JWTs, bearer tokens and `password=…`-style assignments.
enum SecretRedaction {
    /// Each pattern with its replacement: a pattern that keeps a prefix (`Bearer `, `password=`)
    /// captures it as group 1 and puts it back, so only the value goes.
    private static let patterns: [(NSRegularExpression, String)] = [
        // Keys mint as `tskey-auth-<id>-<secret>`; every kind shares the prefix.
        (try! NSRegularExpression(pattern: "tskey-[A-Za-z0-9-]+"), "[redacted]"),
        (try! NSRegularExpression(pattern: "[0-9A-Fa-f]{64,}"), "[redacted]"),
        // Probe output: API keys (`sk-ant-…`, `sk-proj-…`), GitHub tokens, AWS access key ids, JWTs.
        // The left boundary keeps `task-…` and `disk-…` from matching `sk-`.
        (try! NSRegularExpression(pattern: "(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{30,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?<![A-Za-z0-9])AKIA[0-9A-Z]{16}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "eyJ[A-Za-z0-9_-]{20,}\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"), "[redacted]"),
        // Before the generic assignment below, whose `secret` would stop short of this key's name.
        (try! NSRegularExpression(pattern: "(?i)(aws_secret_access_key[\"']?\\s*[=:]\\s*[\"']?)[A-Za-z0-9/+=]{40}"), "$1[redacted]"),
        (try! NSRegularExpression(pattern: "(?i)(\\bBearer\\s+)[A-Za-z0-9._~+/=-]+"), "$1[redacted]"),
        (try! NSRegularExpression(pattern: "(?i)((?:password|passwd|token|secret|api[_-]?key)[\"']?\\s*[=:]\\s*)(?!\\[redacted\\])\\S+"),
         "$1[redacted]"),
    ]

    static func redact(_ text: String) -> String {
        patterns.reduce(text) { text, entry in
            entry.0.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: entry.1)
        }
    }
}
