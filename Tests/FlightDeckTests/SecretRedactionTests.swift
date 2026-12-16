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
        XCTAssertEqual(SecretRedaction.redact(#"{"password": "hunter2"}"#), #"{"password": [redacted]"#)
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
}
