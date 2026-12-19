import Foundation

/// Strips secrets from any text before that text leaves the service. Two are handed to a cloud
/// machine: a Tailscale auth key (`tskey-…`) and the enrollment secret (64 hex characters, and
/// any longer hex run). Both ride in the user-data OpenTofu applies, so a failed apply's
/// diagnostics can quote them, and a boot console can echo them; unredacted, they would land in
/// `infra.json`, a notification, the control socket and the CLI's stderr. The rest are the
/// credential shapes a need probe's output can echo: API keys (`sk-…`), GitHub tokens, AWS
/// access key ids and secret keys, JWTs, bearer tokens and `password=…`-style assignments.
///
/// The end of a test's log goes into the project's tasks, which may be published, so the token forms of other
/// common services are here too, with private keys and the password in a web address.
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
        // Probe output: API keys (`sk-ant-…`, `sk-proj-…`), GitHub tokens, AWS access key ids, JWTs.
        // The left boundary keeps `task-…` and `disk-…` from matching `sk-`.
        (try! NSRegularExpression(pattern: "(?=sk-)" + edge + "sk-[A-Za-z0-9_-]{20,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?=gh[pousr]_)" + edge + "gh[pousr]_[A-Za-z0-9]{30,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?=github_pat_)" + edge + "github_pat_[A-Za-z0-9_]{20,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(?=AKIA|ASIA)" + edge + "(?:AKIA|ASIA)[0-9A-Z]{16}"), "[redacted]"),
        // GitLab, Slack, npm, PyPI, Hugging Face, DigitalOcean, SendGrid, Stripe, Google.
        (try! NSRegularExpression(pattern: "(?=gl|xox|xapp|npm_|pypi|hf_|do|SG\\.|whsec|[srp]k_|AIza|ya29|GOCSPX)" + edge + "(?:gl(?:pat|dt|rt|cbt|ptt|ft|soat|imt|agent|oas)-[A-Za-z0-9._-]{16,}|xox[a-z]-[A-Za-z0-9-]{10,}|xapp-[A-Za-z0-9-]{10,}|npm_[A-Za-z0-9]{30,}|pypi-[A-Za-z0-9_-]{40,}|hf_[A-Za-z0-9]{30,}|do[oprt]_v1_[0-9a-f]{40,}|SG\\.[A-Za-z0-9._-]{40,}|whsec_[A-Za-z0-9+/=]{20,}|[srp]k_(?:live|test)_[A-Za-z0-9]{16,}|AIza[A-Za-z0-9_-]{35}|ya29\\.[A-Za-z0-9._-]{20,}|GOCSPX-[A-Za-z0-9_-]{20,})"), "[redacted]"),
        // After the tokens, one of which is a prefix and as many digits.
        (try! NSRegularExpression(pattern: "[0-9A-Fa-f]{64,}"), "[redacted]"),
        (try! NSRegularExpression(pattern: "(hooks\\.slack\\.com/services/)[A-Za-z0-9/]+"), "$1[redacted]"),
        // Up to its end, or for 100 lines: a test can print the first line of a key and nothing more of it.
        (try! NSRegularExpression(pattern: "-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----(?:(?:[^-\\n]++|-(?!----(?:BEGIN|END) ))*+\\n){0,100}+(?:[^-\\n]++|-(?!----(?:BEGIN|END) ))*+(?:-----END [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----)?+"), "[redacted]"),
        // And from its start, where that was cut off. Not from each line of base64: that would read to the end of the
        // run from every one of them.
        (try! NSRegularExpression(pattern: "(?<![A-Za-z0-9+/=])(?<![A-Za-z0-9+/=]{20}\\s)(?:[A-Za-z0-9+/=]{20,}+\\s++)+-----END [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----"), "[redacted]"),
        // `https://user:password@host`
        (try! NSRegularExpression(pattern: "(://[^\\s:/@]*+:)[^\\s/@]++(?=@)"), "$1[redacted]"),
        (try! NSRegularExpression(pattern: "(?=eyJ)" + edge + "eyJ[A-Za-z0-9_-]{20,}+\\.[A-Za-z0-9_-]++\\.[A-Za-z0-9_-]+"), "[redacted]"),
        // Before the generic assignment below, whose `secret` would stop short of this key's name.
        (try! NSRegularExpression(pattern: "(?i)(aws_secret_access_key[\"']?\\s*[=:]\\s*[\"']?)[A-Za-z0-9/+=]{40}"), "$1[redacted]"),
        (try! NSRegularExpression(pattern: "(?i)(\\b(?:Bearer|Authorization:\\s*Basic)\\s+)[A-Za-z0-9._~+/=-]+"), "$1[redacted]"),
        // `--password x`, with the option's own name in front or not.
        (try! NSRegularExpression(pattern: "(?i)((?<![\\w-])--[a-z-]*(?:password|passwd|passphrase|token|secret|api-?key|access-?key)\\s++)(?![-\\[])(?:\"(?:[^\"\\\\\\n]++|\\\\.)*+(?:\"|(?=\\n)|\\z)|'[^'\\n]*+(?:'|(?=\\n)|\\z)|\\S+)"), "$1[redacted]"),
        // A value in quotes goes whole, to the end of the line where it is not closed.
        (try! NSRegularExpression(pattern: "(?i)((?:password|passwd|passphrase|secret|api[_-]?key|access[_-]?key|private[_-]?key|credentials?)[\"']?\\s*+[=:]\\s*+)(?!\\[redacted\\])(?:\"(?:[^\"\\\\\\n]++|\\\\.)*+(?:\"|(?=\\n)|\\z)|'[^'\\n]*+(?:'|(?=\\n)|\\z)|\\S+)"), "$1[redacted]"),
        // A test's name often ends in "Token", and "Unexpected token: }" is no secret: after a colon, a short word
        // with no digit stays.
        (try! NSRegularExpression(pattern: "(?i)(token[\"']?\\s*+(?:=|:(?!\\s*+[^\\s0-9]{1,15}(?!\\S)))\\s*+)(?!\\[redacted\\])(?:\"(?:[^\"\\\\\\n]++|\\\\.)*+(?:\"|(?=\\n)|\\z)|'[^'\\n]*+(?:'|(?=\\n)|\\z)|\\S+)"), "$1[redacted]"),
        // More services whose keys have a prefix of their own: xAI, Shopify, Groq, Linear, Supabase, Docker, age, and DigitalOcean keys that are not hex.
        (try! NSRegularExpression(pattern: #"(?=xai-|shp|gsk_|lin_|sbp_|dckr_|AGE-|do[opr]_)"# + edge + #"(?:do[opr]_v1_[A-Za-z0-9]{20,}|xai-[A-Za-z0-9]{20,}|shp(?:at|ca|pa|ss)_[A-Za-z0-9]{20,}|gsk_[A-Za-z0-9]{20,}|lin_(?:api|oauth)_[A-Za-z0-9]{16,}|sbp_[A-Za-z0-9]{16,}|dckr_(?:pat|oat)_[A-Za-z0-9_-]{16,}|AGE-SECRET-KEY-[A-Za-z0-9]{16,})"#), "[redacted]"),
    ]

    static func redact(_ text: String) -> String {
        patterns.reduce(text) { text, entry in
            entry.0.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: entry.1)
        }
    }
}
