import XCTest
@testable import IntakeKit

final class NeedBlockTests: XCTestCase {
    func testRoundTripsThroughDescription() {
        let need = Need(kind: .credential, source: .declared, evidence: "Deploys need AWS",
                        anyOf: [NeedAlternative(label: "Access key", probe: .env("AWS_ACCESS_KEY_ID")),
                                NeedAlternative(label: "Profile", probe: .env("AWS_PROFILE"))],
                        met: NeedResolution(reason: "Set by hand", at: Date(timeIntervalSince1970: 1_700_000_000.25)))
        let description = NeedBlock.appending(need, to: "Provide AWS credentials.")
        XCTAssertTrue(description.contains("\"any_of\""))
        XCTAssertEqual(NeedBlock.parse(in: description), need)
    }

    func testProbeWireShapes() throws {
        let long = Data(#"{"command":"aws ec2 describe-instances","timeout_s":500}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(NeedProbe.self, from: long),
                       .command("aws ec2 describe-instances", timeoutSeconds: 120))
        let short = Data(#"{"command":"true","timeout_s":0}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(NeedProbe.self, from: short), .command("true", timeoutSeconds: 1))
        let env = Data(#"{"env":"TOKEN"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(NeedProbe.self, from: env), .env("TOKEN"))
    }

    func testInferredWithoutEvidenceIsRejected() {
        let bare = "```fd-need\n{\"kind\":\"credential\",\"source\":\"inferred\"}\n```"
        XCTAssertNil(NeedBlock.parse(in: bare))
        let empty = "```fd-need\n{\"kind\":\"credential\",\"source\":\"blocked\",\"evidence\":\"  \"}\n```"
        XCTAssertNil(NeedBlock.parse(in: empty))
        let ok = "```fd-need\n{\"kind\":\"credential\",\"source\":\"inferred\",\"evidence\":\"uses S3\"}\n```"
        XCTAssertEqual(NeedBlock.parse(in: ok)?.evidence, "uses S3")
    }

    func testProbeOnSignoffIsDropped() {
        let text = "```fd-need\n{\"kind\":\"signoff\",\"source\":\"declared\",\"probe\":{\"env\":\"X\"}}\n```"
        let need = NeedBlock.parse(in: text)
        XCTAssertEqual(need?.kind, .signoff)
        XCTAssertNil(need?.probe)
    }

    /// Final review M14: a kind that takes no probe keeps none in its `any_of` alternatives either.
    func testAnyOfProbesOnSignoffAreDropped() throws {
        let need = Need(kind: .signoff, source: .declared,
                        anyOf: [NeedAlternative(label: "Legal", probe: .env("X")), NeedAlternative(label: "CEO")])
        XCTAssertEqual(need.anyOf, [NeedAlternative(label: "Legal"), NeedAlternative(label: "CEO")])
        let text = "```fd-need\n{\"kind\":\"approval\",\"source\":\"declared\",\"any_of\":[{\"label\":\"A\",\"probe\":{\"command\":\"true\"}}]}\n```"
        XCTAssertEqual(NeedBlock.parse(in: text)?.anyOf, [NeedAlternative(label: "A")])
        let credential = Need(kind: .credential, source: .declared, anyOf: [NeedAlternative(label: "Key", probe: .env("K"))])
        XCTAssertEqual(credential.anyOf?.first?.probe, .env("K"), "a probe-taking kind keeps them")
    }

    /// Final review M13: the probes a click runs. One `any_of` alternative with none means the
    /// person's word settles it, so there is nothing to run.
    func testProbesToRun() {
        XCTAssertEqual(Need(kind: .infra, source: .declared, probe: .env("A")).probesToRun, [.env("A")])
        XCTAssertEqual(Need(kind: .infra, source: .declared,
                            anyOf: [NeedAlternative(label: "a", probe: .env("A")), NeedAlternative(label: "b", probe: .env("B"))]).probesToRun,
                       [.env("A"), .env("B")])
        XCTAssertEqual(Need(kind: .infra, source: .declared,
                            anyOf: [NeedAlternative(label: "a", probe: .env("A")), NeedAlternative(label: "b")]).probesToRun, [])
        XCTAssertEqual(Need(kind: .approval, source: .declared).probesToRun, [])
    }

    func testFirstFenceThatDecodesWins() {
        let text = "```fd-need\nnot json\n```\n\n```fd-need\n{\"kind\":\"infra\",\"source\":\"declared\"}\n```"
        XCTAssertEqual(NeedBlock.parse(in: text)?.kind, .infra)
    }

    func testStrippingLeavesProse() {
        let need = Need(kind: .approval, source: .declared)
        let withBlock = NeedBlock.appending(need, to: "Get legal approval.\n\nSecond paragraph.")
        XCTAssertEqual(NeedBlock.stripping(from: withBlock), "Get legal approval.\n\nSecond paragraph.")
        XCTAssertEqual(NeedBlock.stripping(from: "No block here."), "No block here.")
        XCTAssertNil(NeedBlock.parse(in: NeedBlock.stripping(from: withBlock)))
    }

    func testLabels() {
        XCTAssertEqual(Need(kind: .outbound, source: .declared).labels, ["need", "need:outbound"])
    }
}
