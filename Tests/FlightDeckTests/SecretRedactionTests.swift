import XCTest
@testable import FlightDeck

final class SecretRedactionTests: XCTestCase {
    func testWordsEndingInSkAreNotMangled() {
        let text = "disk-aaaaaaaaaaaaaaaaaaaaaaaa and task-bbbbbbbbbbbbbbbbbbbbbbbb"
        XCTAssertEqual(SecretRedaction.redact(text), text)
    }

    func testRealShapedKeysAreRedacted() {
        let text = "key=sk-ant-api03-\(String(repeating: "a", count: 30)) (sk-proj-\(String(repeating: "B", count: 30)))"
        XCTAssertEqual(SecretRedaction.redact(text), "key=[redacted] ([redacted])")
        XCTAssertEqual(SecretRedaction.redact("AKIAABCDEFGHIJKLMNOP"), "[redacted]")
        XCTAssertEqual(SecretRedaction.redact("ghp_\(String(repeating: "a", count: 36))"), "[redacted]")
    }

    /// Final review M10: bearer tokens, `name=value` secrets (only the value goes) and AWS
    /// secret access keys.
    func testBearerAndAssignedSecretsAreRedacted() {
        XCTAssertEqual(SecretRedaction.redact("Authorization: Bearer abc.DEF-123_xyz"), "Authorization: Bearer [redacted]")
        XCTAssertEqual(SecretRedaction.redact("password=hunter2 user=sam"), "password=[redacted] user=sam")
        XCTAssertEqual(SecretRedaction.redact("PASSWD: hunter2"), "PASSWD: [redacted]")
        XCTAssertEqual(SecretRedaction.redact("access_token=abc123"), "access_token=[redacted]")
        XCTAssertEqual(SecretRedaction.redact("client secret = s3cr3t"), "client secret = [redacted]")
        XCTAssertEqual(SecretRedaction.redact("API-KEY:xyz api_key = q apikey=r"), "API-KEY:[redacted] api_key = [redacted] apikey=[redacted]")
        XCTAssertEqual(SecretRedaction.redact(#"{"password": "hunter2"}"#), #"{"password": [redacted]}"#)
        let aws = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        XCTAssertEqual(aws.count, 40)
        XCTAssertEqual(SecretRedaction.redact("aws_secret_access_key = \(aws)"), "aws_secret_access_key = [redacted]")
        XCTAssertEqual(SecretRedaction.redact("AWS_SECRET_ACCESS_KEY=\(aws)"), "AWS_SECRET_ACCESS_KEY=[redacted]")
        XCTAssertEqual(SecretRedaction.redact("no secrets in this sentence"), "no secrets in this sentence")
    }

    /// A test's log can print any of these, and its end goes into a task.
    func testTheTokensOfOtherServicesAreRedacted() {
        func run(_ n: Int) -> String { String(repeating: "aB3", count: n) }
        for token in ["github_pat_11ABCDEFG0_" + run(10), "ASIAABCDEFGHIJKLMNOP", "glpat-" + run(8), "xoxb-123456789012-" + run(6), "xapp-1-A1-" + run(6),
                      "npm_" + run(12), "pypi-" + run(20), "hf_" + run(12), "dop_v1_" + String(repeating: "0af1", count: 16), "SG." + run(8) + "." + run(14),
                      "sk_live_" + run(8), "rk_test_" + run(8), "whsec_" + run(10), "AIza" + String(repeating: "x", count: 35), "ya29." + run(10), "GOCSPX-" + run(9)] {
            XCTAssertEqual(SecretRedaction.redact("with \(token) in it"), "with [redacted] in it", token)
        }
        XCTAssertEqual(SecretRedaction.redact("git clone https://me:hunter2@example.com/a/b"), "git clone https://me:[redacted]@example.com/a/b")
        XCTAssertEqual(SecretRedaction.redact("POST https://hooks.slack.com/services/T0/B0/abc"), "POST https://hooks.slack.com/services/[redacted]")
        XCTAssertEqual(SecretRedaction.redact("Authorization: Basic dXNlcjpwdw=="), "Authorization: Basic [redacted]")
        XCTAssertEqual(SecretRedaction.redact("private_key=abc credentials: def"), "private_key=[redacted] credentials: [redacted]")
        let key = "-----BEGIN RSA PRIVATE KEY-----\n\(run(20))\n\(run(20))\n-----END RSA PRIVATE KEY-----"
        XCTAssertEqual(SecretRedaction.redact("a\n\(key)\nb"), "a\n[redacted]\nb")
        // The end of a log can begin or stop in the middle of one.
        XCTAssertEqual(SecretRedaction.redact(String(key.dropLast(40))), "[redacted]")
        XCTAssertEqual(SecretRedaction.redact(String(key.dropFirst(32))), "[redacted]")
    }

    func testOrdinaryNamesStay() {
        for text in ["global-variables-are-not-allowed-here", "npm_config_registry is not set at all", "hf_model_name_is_long_enough", "https://example.com:8080/a@b/c",
                     "testKeychainTokenIsStored passed", "GlyphTests.swift:12 failed"] {
            XCTAssertEqual(SecretRedaction.redact(text), text)
        }
    }

    /// For each pattern, the text that it has to look at longest without a match.
    func testNoPatternTakesLong() {
        func long(_ part: String) -> String { String(repeating: part, count: 100_000 / part.count) }
        for (name, text) in [
            ("base64", long("aB3+/")), ("base64 in lines", long(String(repeating: "aB3+", count: 16) + "\n")), ("hex", long("0aF") + "x"), ("jwt", long("eyJ")),
            ("jwt with a dot", long("eyJ") + "."), ("jwt parts", long("eyJaaaaaaaaaaaaaaaaaaaaaa.")), ("key starts", long("-----BEGIN ")), ("key start", "-----BEGIN PRIVATE KEY-----" + long("a\n")),
            ("keys", long("-----BEGIN A PRIVATE KEY-----")), ("address", "://" + long("a")), ("addresses", long("://a:")), ("address with a password", "://a:" + long("b")),
            ("dashes", long("-")), ("flags", long("--a")), ("flag", "--" + long("a-") + "password"), ("flag and blanks", "--password" + long(" ")), ("assignments", long("password=\"")),
            ("assignment and blanks", "password" + long(" ")), ("value of blanks", "password:" + long(" ")), ("quoted", "password=\"" + long("\\\"")), ("tokens", long("token:")),
            ("bearer", "Bearer" + long(" ")), ("bearers", long("Bearer ")), ("aws", "aws_secret_access_key" + long(" ")), ("sk", long("sk-")), ("github", long("ghp_")), ("gitlab", long("glpat-")),
            ("slack", long("xoxb-")), ("slack hook", long("hooks.slack.com/services/")), ("tailscale", long("tskey-")), ("sendgrid", long("SG.")), ("google", long("AIza")), ("words", long("word "))] {
            let start = ProcessInfo.processInfo.systemUptime
            _ = SecretRedaction.redact(text)
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1, name)
        }
    }

    /// A test's name often ends in "Token", and its message would go with the word after it.
    func testWordsAfterTokenStay() {
        for text in ["testRefreshToken: XCTAssertEqual failed", "Unexpected token: }", "token: String"] { XCTAssertEqual(SecretRedaction.redact(text), text) }
        XCTAssertEqual(SecretRedaction.redact("token: abc123 x"), "token: [redacted] x")
        XCTAssertEqual(SecretRedaction.redact("token: abcdefghijklmnopq x"), "token: [redacted] x", "16 characters and more")
        XCTAssertEqual(SecretRedaction.redact("token=abcdef x"), "token=[redacted] x")
        XCTAssertEqual(SecretRedaction.redact("password: hunter x"), "password: [redacted] x")
    }

    func testOptionsAndQuotedValues() {
        XCTAssertEqual(SecretRedaction.redact("run --password hunter2 --token abc -v"), "run --password [redacted] --token [redacted] -v")
        XCTAssertEqual(SecretRedaction.redact("run --db-password 'my pass word' -v"), "run --db-password [redacted] -v")
        XCTAssertEqual(SecretRedaction.redact("run --password --verbose"), "run --password --verbose", "no value")
        XCTAssertEqual(SecretRedaction.redact("password=\"my pass word\" user=sam"), "password=[redacted] user=sam")
        XCTAssertEqual(SecretRedaction.redact(#"secret: "a \" b" then"#), "secret: [redacted] then")
    }

    /// A test that prints one line of a key must not cost the rest of its log.
    func testAKeyThatNeverEndsStopsSomewhere() {
        let text = "-----BEGIN PRIVATE KEY-----\n" + String(repeating: "aGVsbG8=\n", count: 120) + "the end"
        let left = SecretRedaction.redact(text)
        XCTAssertTrue(left.hasPrefix("[redacted]") && left.hasSuffix("the end"), String(left.suffix(40)))
        XCTAssertLessThan(left.count, 300)
    }

    /// A tool's output is often JSON in a string, where the `n` of `\n` stands before the key.
    func testAKeyBehindAnEscapedNewlineIsRedacted() {
        let key = String(repeating: "aB3d", count: 10)
        for secret in ["sk-ant-\(key)", "ghp_\(key)", "AKIAABCDEFGHIJKLMNOP", "xoxb-\(key)"] {
            for escape in [#"\n"#, #"\t"#, #"\u000a"#, "%0A"] {
                XCTAssertEqual(SecretRedaction.redact("done\(escape)\(secret) end"), "done\(escape)[redacted] end")
            }
        }
    }

    /// A PGP key ends in "BLOCK", and so does the line before the end of one whose start was cut off.
    func testAPGPPrivateKeyBlockIsRedacted() {
        let body = String(repeating: "lQdGBF8x", count: 10)
        let key = "-----BEGIN PGP PRIVATE KEY BLOCK-----\n\n\(body)\n\(body)\n-----END PGP PRIVATE KEY BLOCK-----"
        XCTAssertEqual(SecretRedaction.redact("a\n\(key)\nb"), "a\n[redacted]\nb")
        XCTAssertEqual(SecretRedaction.redact(String(key.dropFirst(40))), "[redacted]")
        XCTAssertEqual(SecretRedaction.redact(String(key.dropLast(40))), "[redacted]")
    }

    /// The end of a key whose start was cut off looks back over lines of base64: it must not do that from each one.
    func testManyLinesOfBase64CostAboutAsMuchAsTheirLength() {
        let line = String(repeating: "aB3+/xYz", count: 9) + "aB3+\n"
        let text = String(repeating: line, count: 400_000 / line.count)
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(SecretRedaction.redact(text), text)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.5)
    }

    func testTheKeysOfMoreServicesAndAWholeQuotedValueAreRedacted() {
        let key = String(repeating: "aB3d", count: 10)
        for prefix in ["whsec_", "hf_", "SG.", "shpat_", "gsk_", "dop_v1_", "pypi-", "lin_api_", "glpat-", "github_pat_", "npm_", "xai-", "sk_live_"] {
            XCTAssertEqual(SecretRedaction.redact("key \(prefix)\(key) end"), "key [redacted] end")
        }
        XCTAssertEqual(SecretRedaction.redact(#"password="correct horse" user=sam"#), "password=[redacted] user=sam")
        XCTAssertEqual(SecretRedaction.redact("a\n-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\nb"), "a\n[redacted]\nb")
    }
}
