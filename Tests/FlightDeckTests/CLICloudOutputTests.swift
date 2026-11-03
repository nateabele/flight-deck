import FleetKit
import XCTest

final class CLICloudOutputTests: XCTestCase {
    private func hit(_ id: String, origin: ConversationOrigin?, branch: String? = nil) -> TranscriptHit {
        TranscriptHit(rowID: 1, conversationID: id, projectPath: "/w/a", conversationName: "Fix login",
                      snippet: "", timestamp: Date(), offset: 0, origin: origin,
                      repo: origin == .cloud ? "acme/web" : nil, branch: branch)
    }

    func testSearchPrintsCloudMarkerAndRepo() {
        XCTAssertEqual(CLIOutput.searchHits([hit("cse_X", origin: .cloud, branch: "main")]),
                       "☁ Fix login  acme/web · main  cse_X")
        XCTAssertEqual(CLIOutput.searchHits([hit("cse_X", origin: .cloud)]), "☁ Fix login  acme/web  cse_X")
        XCTAssertEqual(CLIOutput.searchHits([hit("abc", origin: nil)]), "Fix login  /w/a  abc")
    }

    func testNeedsCheckoutMessage() {
        XCTAssertEqual(CLIOutput.openFailure(code: "needs_checkout", repo: "acme/web"),
                       "no checkout of acme/web found; pass --project PATH")
        XCTAssertEqual(CLIOutput.openFailure(code: "needs_checkout"), "no checkout found; pass --project PATH")
        XCTAssertEqual(CLIOutput.openFailure(code: "no_repository"),
                       "this cloud session has no repository to teleport into")
        XCTAssertEqual(CLIOutput.openFailure(code: "needs_mac"), "choose a folder on the Mac")
        XCTAssertEqual(CLIOutput.openFailure(code: "account_unavailable"),
                       "this cloud session's account is not signed in on the Mac")
        XCTAssertNil(CLIOutput.openFailure(code: "other"))
    }

    // MARK: - An open refusal: prose for a person, the bare code for a script

    private var out: [String] = []
    private var err: [String] = []
    private var code: Int32?

    private func refuseOpen(_ wire: String, json: Bool, isTTY: Bool) throws -> FakeTransport {
        out = []; err = []; code = nil
        let t = FakeTransport()
        let invocation = try CLIArguments.parse(["open", "cse_X"])
        let runner = CLIRunner(invocation: invocation, transport: t,
                               context: CLIContext(selfID: nil, cwd: "/w/a", json: json, isTTY: isTTY),
                               out: { self.out.append($0) }, err: { self.err.append($0) },
                               finish: { self.code = $0 }, schedule: { _, _ in })
        runner.run()
        t.push(.snapshot(seq: 1, fleet: FleetSnapshot(projects: []), reason: .initial))
        guard case .req(let cid, .openConversation("cse_X", "", false)) = t.sent.last else {
            XCTFail("a cloud open says the Mac may not show its picker: \(t.sent)")
            return t
        }
        t.push(.err(cid: cid, code: wire))
        return t
    }

    func testOpenRefusalIsProseOnATerminal() throws {
        for (wire, prose) in [("needs_checkout", "no checkout found; pass --project PATH"),
                              ("no_repository", "this cloud session has no repository to teleport into"),
                              ("needs_mac", "choose a folder on the Mac"),
                              ("account_unavailable", "this cloud session's account is not signed in on the Mac")] {
            _ = try refuseOpen(wire, json: false, isTTY: true)
            XCTAssertEqual(err, ["flightdeck: \(prose)"], wire)
            XCTAssertEqual(code, 1)
        }
    }

    func testOpenRefusalIsTheBareCodeWhenPipedOrWithJSON() throws {
        for wire in ["needs_checkout", "no_repository", "needs_mac", "account_unavailable"] {
            _ = try refuseOpen(wire, json: false, isTTY: false)
            XCTAssertEqual(err, [wire], "piped: \(wire)")
            XCTAssertEqual(code, 1)
            _ = try refuseOpen(wire, json: true, isTTY: true)
            XCTAssertEqual(err, [wire], "--json: \(wire)")
            XCTAssertEqual(code, 1)
        }
    }
}
