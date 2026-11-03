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
        XCTAssertNil(CLIOutput.openFailure(code: "other"))
    }
}
