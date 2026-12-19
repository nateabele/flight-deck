import Foundation

/// Strips secrets from any text before that text leaves the service. Two are handed to a cloud
/// machine: a Tailscale auth key (`tskey-…`) and the enrollment secret (64 hex characters, and
/// any longer hex run). Both ride in the user-data OpenTofu applies, so a failed apply's
/// diagnostics can quote them, and a boot console can echo them; unredacted, they would land in
/// `infra.json`, a notification, the control socket and the CLI's stderr. The rest are the
/// credential shapes a need probe's output can echo: API keys (`sk-…`), GitHub tokens, AWS
/// access key ids and secret keys, JWTs, bearer tokens and `password=…`-style assignments.
///
/// A bug report (`BugReportRules`) starts from these too, and adds what only text about to leave this
/// Mac needs.
enum SecretRedaction {
    /// Where a key can start: not inside a word, but right after an escape, as the output of a tool is
    /// often JSON in a string and there the `n` of `\n` stands before a line's first character. And
    /// right after a colour, whose `[32m` ends in a letter.
    /// Each rule asks for its prefix before this, which is much slower to look for at every character.
    private static let edge = #"(?:(?<![A-Za-z0-9])|(?<=\\[nrt])|(?<=\\u[0-9A-Fa-f]{4})|(?<=%[0-9A-Fa-f]{2})|(?<=\[[0-9;]{1,12}m))"#

    /// Each pattern with its replacement: a pattern that keeps a prefix (`Bearer `, `password=`)
    /// captures it as group 1 and puts it back, so only the value goes.
    private static let patterns: [(NSRegularExpression, String)] = [
        // Keys mint as `tskey-auth-<id>-<secret>`; every kind shares the prefix.
        (try! NSRegularExpression(pattern: "tskey-[A-Za-z0-9-]+"), "[redacted]"),
        (try! NSRegularExpression(pattern: "[0-9A-Fa-f]{64,}"), "[redacted]"),
        // Probe output: API keys (`sk-ant-…`, `sk-proj-…`), GitHub tokens, AWS access key ids, JWTs.
        // The left boundary keeps `task-…` and `disk-…` from matching `sk-`.
        (try! NSRegularExpression(pattern: "(?=sk-)" + edge + "sk-[A-Za-z0-9_-]{20,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?=gh[pousr]_)" + edge + "gh[pousr]_[A-Za-z0-9]{30,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?=AKIA|ASIA)" + edge + "(?:AKIA|ASIA)[0-9A-Z]{16}"), "[redacted]"),
        // The services whose keys have a prefix of their own: Slack, Google, GitLab, GitHub, npm, xAI,
        // Stripe, Hugging Face, SendGrid, Shopify, Groq, DigitalOcean, PyPI, Linear, Supabase, Docker, age.
        (try! NSRegularExpression(pattern: #"(?=xox|AIza|ya29|glpat|github_|npm_|xai-|[srp]k_|whsec|hf_|SG\.|shp|gsk_|do[opr]_|pypi|lin_|sbp_|dckr_|AGE-)"# + edge + #"(?:xox[abeoprs]-[A-Za-z0-9-]{10,}|AIza[A-Za-z0-9_-]{30,}|ya29\.[A-Za-z0-9_-]{20,}|glpat-[A-Za-z0-9_-]{16,}|github_pat_[A-Za-z0-9_]{20,}|npm_[A-Za-z0-9]{30,}|xai-[A-Za-z0-9]{20,}|(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}|whsec_[A-Za-z0-9+/=_-]{16,}|hf_[A-Za-z0-9]{20,}|SG\.[A-Za-z0-9._-]{20,}|shp(?:at|ca|pa|ss)_[A-Za-z0-9]{20,}|gsk_[A-Za-z0-9]{20,}|do[opr]_v1_[A-Za-z0-9]{20,}|pypi-[A-Za-z0-9_-]{16,}|lin_(?:api|oauth)_[A-Za-z0-9]{16,}|sbp_[A-Za-z0-9]{16,}|dckr_(?:pat|oat)_[A-Za-z0-9_-]{16,}|AGE-SECRET-KEY-[A-Za-z0-9]{16,})"#), "[redacted]"),
        (try! NSRegularExpression(pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|\z)"#), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?=eyJ)" + edge + "eyJ[A-Za-z0-9_-]{20,}\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"), "[redacted]"),
        // Before the generic assignment below, whose `secret` would stop short of this key's name.
        (try! NSRegularExpression(pattern: "(?i)(aws_secret_access_key[\"']?\\s*[=:]\\s*[\"']?)[A-Za-z0-9/+=]{40}"), "$1[redacted]"),
        (try! NSRegularExpression(pattern: "(?i)(\\bBearer\\s+)[A-Za-z0-9._~+/=-]+"), "$1[redacted]"),
        (try! NSRegularExpression(pattern: "(?i)((?:password|passwd|token|secret|api[_-]?key)[\"']?\\s*[=:]\\s*)(?!\\[redacted\\])(?:\"[^\"\\n]*\"\\S*|'[^'\\n]*'\\S*|\\S+)"),
         "$1[redacted]"),
    ]

    static func redact(_ text: String) -> String {
        patterns.reduce(text) { text, entry in
            entry.0.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: entry.1)
        }
    }
}
