import IntakeKit
import XCTest
@testable import FlightDeck

final class ClaudeCloudCatalogTests: XCTestCase {
    private final class Token {}

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle(for: Token.self).url(forResource: name, withExtension: "json", subdirectory: "Fixtures/cloud"),
            "missing fixture \(name).json")
        return try Data(contentsOf: url)
    }

    /// Answers from a script, in order, and records every URL and header set it was asked for.
    private final class FakeHTTP: CloudHTTP, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [(Data, Int)]
        private(set) var urls: [URL] = []
        private(set) var headers: [[String: String]] = []

        init(_ replies: [(Data, Int)]) { self.replies = replies }

        func get(_ url: URL, headers: [String: String]) async throws -> (Data, Int) {
            lock.lock(); defer { lock.unlock() }
            urls.append(url)
            self.headers.append(headers)
            return replies.isEmpty ? (Data("{}".utf8), 200) : replies.removeFirst()
        }
    }

    private struct FakeCredentials: ClaudeCredentialReading {
        var token: CloudAccessToken?
        var error: Error?
        func token(forConfigHome home: URL, isBuiltIn: Bool) throws -> CloudAccessToken? {
            if let error { throw error }
            return token
        }
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let account = AgentAccount(agent: .claude, displayName: "Test", home: AgentID.claude.builtInHome)

    private func catalog(_ http: FakeHTTP, token: CloudAccessToken? = CloudAccessToken(value: "tok", expiresAt: nil))
        -> ClaudeCloudCatalog
    {
        let moment = now
        return ClaudeCloudCatalog(http: http, credentials: FakeCredentials(token: token), now: { moment })
    }

    func testDecodesSummaryFields() async throws {
        let http = FakeHTTP([(try fixture("sessions-page1"), 200)])
        let page = try await catalog(http).sessions(for: account, page: nil)
        let first = try XCTUnwrap(page.sessions.first)
        XCTAssertEqual(first.id.rawValue, "cse_01SyntheticAAAAAAAAAAAAAAA")
        XCTAssertEqual(first.repo, "orchard/beacon")
        XCTAssertEqual(first.branch, "scratch/field-encryption-spike")
        XCTAssertEqual(first.baseRevision, "abc123")
        XCTAssertEqual(first.state, .completed)
        XCTAssertEqual(first.origin, "ios")
        XCTAssertEqual(first.createdAt, Date(timeIntervalSince1970: 1_793_350_800))
        XCTAssertEqual(first.updatedAt, Date(timeIntervalSince1970: 1_793_359_800.5))
        XCTAssertEqual(page.sessions[1].state, .archived)
        XCTAssertEqual(http.urls.first?.absoluteString, "https://api.anthropic.com/v1/code/sessions?limit=100")
        XCTAssertEqual(http.headers.first?["Authorization"], "Bearer tok")
        XCTAssertEqual(http.headers.first?["anthropic-version"], "2023-06-01")
        XCTAssertEqual(http.headers.first?["Content-Type"], "application/json")
    }

    func testFollowsNextCursorAcrossPages() async throws {
        let http = FakeHTTP([(try fixture("sessions-page1"), 200), (try fixture("sessions-page2"), 200)])
        let catalog = catalog(http)
        let first = try await catalog.sessions(for: account, page: nil)
        XCTAssertEqual(first.next, CloudPageToken(rawValue: "cursor-page-2"))
        let second = try await catalog.sessions(for: account, page: first.next)
        XCTAssertNil(second.next)
        XCTAssertEqual(second.sessions.first?.state, .needsInput)
        XCTAssertFalse(http.urls[0].absoluteString.contains("cursor="))
        XCTAssertTrue(http.urls[1].absoluteString.contains("cursor=cursor-page-2"))
        XCTAssertFalse(http.urls[1].absoluteString.contains("resume_token"))
    }

    func testRepoFromSourceURLWhenNoOutcome() async throws {
        XCTAssertEqual(ClaudeCloudCatalog.repo(fromSourceURL: "https://github.com/Orchard/beacon"), "orchard/beacon")
        XCTAssertEqual(ClaudeCloudCatalog.repo(fromSourceURL: "git@github.com:Orchard/beacon.git"), "orchard/beacon")
        let http = FakeHTTP([(try fixture("sessions-page1"), 200)])
        let page = try await catalog(http).sessions(for: account, page: nil)
        XCTAssertEqual(page.sessions[1].repo, "orchard/beacon")
        XCTAssertNil(page.sessions[1].branch)
    }

    func testExpiredTokenThrowsWithoutRequest() async {
        let http = FakeHTTP([])
        let expired = CloudAccessToken(value: "tok", expiresAt: now.addingTimeInterval(-1))
        do {
            _ = try await catalog(http, token: expired).sessions(for: account, page: nil)
            XCTFail("expected tokenExpired")
        } catch {
            XCTAssertEqual(error as? CloudCatalogError, .tokenExpired)
        }
        XCTAssertTrue(http.urls.isEmpty)
    }

    func testMissingTokenThrowsWithoutRequest() async {
        let http = FakeHTTP([])
        do {
            _ = try await catalog(http, token: nil).sessions(for: account, page: nil)
            XCTFail("expected tokenMissing")
        } catch {
            XCTAssertEqual(error as? CloudCatalogError, .tokenMissing)
        }
        XCTAssertTrue(http.urls.isEmpty)
    }

    /// C1/R3. A keychain that will not hand the token over — refused, or `security` killed at
    /// its deadline (`status` nil) — is `.keychainDenied`, and nothing is sent.
    func testKeychainRefusalThrowsKeychainDenied() async {
        for status: Int32? in [51, nil] {
            let http = FakeHTTP([])
            let catalog = ClaudeCloudCatalog(
                http: http, credentials: FakeCredentials(error: KeychainClaudeCredentialReader.KeychainError(status: status)))
            XCTAssertThrowsError(try catalog.accessToken(for: account)) {
                XCTAssertEqual($0 as? CloudCatalogError, .keychainDenied, "\(String(describing: status))")
            }
            XCTAssertTrue(http.urls.isEmpty)
        }
    }

    /// C1. The token read once is what every request carries; the catalog does not read again.
    func testRequestsCarryTheTokenTheyAreGiven() async throws {
        let http = FakeHTTP([(try fixture("sessions-page1"), 200)])
        _ = try await catalog(http, token: nil).sessions(page: nil, token: CloudAccessToken(value: "given", expiresAt: nil))
        XCTAssertEqual(http.headers.first?["Authorization"], "Bearer given")
    }

    /// M1. A cursor is opaque: a `+` left raw reads as a space on the server, and `&`/`=` would
    /// split the query.
    func testCursorIsPercentEncoded() async throws {
        let http = FakeHTTP([(Data(#"{"data":[]}"#.utf8), 200), (Data(#"{"data":[]}"#.utf8), 200)])
        _ = try await catalog(http).sessions(for: account, page: CloudPageToken(rawValue: "a+b/c=&d"))
        XCTAssertEqual(http.urls.first?.absoluteString,
                       "https://api.anthropic.com/v1/code/sessions?limit=100&cursor=a%2Bb/c%3D%26d")
        _ = try await catalog(http).messages(of: CloudSessionID(rawValue: "cse_X"), for: account, afterSequence: nil)
        XCTAssertEqual(http.urls.last?.absoluteString, "https://api.anthropic.com/v1/code/sessions/cse_X/events?limit=500")
    }

    /// M2. An id that is not `[A-Za-z0-9_]+` is not one the API mints; it would go into a URL
    /// path and a `claude --teleport` argument, so the row is dropped.
    func testRowsWithMalformedIDsAreDropped() async throws {
        let body = #"{"data":[{"id":"cse_Good_01"},{"id":"../x"},{"id":"cse a"},{"id":""},{"id":"cse;rm"}]}"#
        let http = FakeHTTP([(Data(body.utf8), 200)])
        let page = try await catalog(http).sessions(for: account, page: nil)
        XCTAssertEqual(page.sessions.map(\.id.rawValue), ["cse_Good_01"])
    }

    func test401MapsToUnauthorized() async {
        let http = FakeHTTP([(Data("{}".utf8), 401)])
        do {
            _ = try await catalog(http).sessions(for: account, page: nil)
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertEqual(error as? CloudCatalogError, .unauthorized)
        }
    }

    func testMessagesKeepUserAssistantTextOnlyOldestFirst() async throws {
        let http = FakeHTTP([(try fixture("events-page1"), 200), (try fixture("events-page2"), 200)])
        let id = CloudSessionID(rawValue: "cse_X")
        let messages = try await catalog(http).messages(of: id, for: account, afterSequence: nil)
        XCTAssertEqual(messages.map(\.sequence), [1, 3, 6])
        XCTAssertEqual(messages.map(\.role), [.user, .assistant, .assistant])
        XCTAssertEqual(messages.map(\.text), ["First: please start.", "Third: working on it.", "Sixth: done."])
        XCTAssertEqual(messages[0].timestamp, Date(timeIntervalSince1970: 1_793_354_401))
        XCTAssertEqual(http.urls[0].absoluteString,
                       "https://api.anthropic.com/v1/code/sessions/cse_X/events?limit=500")
        XCTAssertTrue(http.urls[1].absoluteString.contains("cursor=4"))
    }

    func testMessagesAfterSequenceSkipsOlder() async throws {
        let http = FakeHTTP([(try fixture("events-page1"), 200), (try fixture("events-page2"), 200)])
        let messages = try await catalog(http).messages(
            of: CloudSessionID(rawValue: "cse_X"), for: account, afterSequence: 3)
        XCTAssertEqual(messages.map(\.sequence), [6])
        XCTAssertEqual(http.urls.count, 2, "page 2 holds the boundary event, so it is still read")
    }

    func testMessagesAfterSequenceStopsPagingWithinFirstPage() async throws {
        let http = FakeHTTP([(try fixture("events-page1"), 200), (try fixture("events-page2"), 200)])
        let messages = try await catalog(http).messages(
            of: CloudSessionID(rawValue: "cse_X"), for: account, afterSequence: 5)
        XCTAssertEqual(messages.map(\.sequence), [6])
        XCTAssertEqual(http.urls.count, 1)
    }

    /// A server that answers with the cursor it was just asked for would be paged forever.
    func testRepeatedCursorThrowsInsteadOfLooping() async {
        let page = Data(#"{"data":[],"next_cursor":"stuck"}"#.utf8)
        let http = FakeHTTP([(page, 200), (page, 200), (page, 200)])
        do {
            _ = try await catalog(http).messages(of: CloudSessionID(rawValue: "cse_X"), for: account, afterSequence: nil)
            XCTFail("expected a decoding error")
        } catch {
            XCTAssertEqual(error as? CloudCatalogError, .decoding("repeated cursor"))
        }
        XCTAssertEqual(http.urls.count, 2)
    }

    func testPagingStopsAtThePageCap() throws {
        let next = CloudPageToken(rawValue: "b")
        XCTAssertEqual(try CloudPageToken.advance(from: CloudPageToken(rawValue: "a"), to: next, pages: 1), next)
        XCTAssertNil(try CloudPageToken.advance(from: next, to: nil, pages: 1))
        XCTAssertThrowsError(try CloudPageToken.advance(from: nil, to: next, pages: CloudPageToken.maxPages))
    }

    func testTeleportCommand() {
        let command = ClaudeCloudCatalog().teleportCommand(
            CloudSessionID(rawValue: "cse_X"), localID: UUID(uuidString: "0E79FC8C-1ABB-4136-8325-FF2504466546")!,
            flags: [])
        XCTAssertEqual(command, "claude --teleport cse_X --session-id 0e79fc8c-1abb-4136-8325-ff2504466546\n")
    }

    func testClaudeAdapterExposesCatalog() {
        XCTAssertNotNil(AgentID.claude.cloudCatalog)
    }
}
