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

    /// A tool's output is often JSON in a string, where the `n` of `\n` stands before the key.
    func testAKeyBehindAnEscapedNewlineIsRedacted() {
        let key = String(repeating: "aB3d", count: 10)
        for secret in ["sk-ant-\(key)", "ghp_\(key)", "AKIAABCDEFGHIJKLMNOP", "xoxb-\(key)"] {
            for escape in [#"\n"#, #"\t"#, #"\u000a"#, "%0A"] {
                XCTAssertEqual(SecretRedaction.redact("done\(escape)\(secret) end"), "done\(escape)[redacted] end")
            }
        }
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
