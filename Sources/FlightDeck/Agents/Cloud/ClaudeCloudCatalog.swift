import Foundation
import OSLog

/// **Claude Code Web sessions over `api.anthropic.com/v1/code/sessions`.** Authenticated with the
/// account's OAuth access token, read (never refreshed) from the keychain.
///
/// Both endpoints page newest-first with `cursor=<next_cursor>`; `resume_token` is not a paging
/// parameter. The events endpoint has no server-side "after" filter, so `messages(of:for:afterSequence:)`
/// stops at the first event it has already seen.
struct ClaudeCloudCatalog: AgentCloudCatalog {
    private static let base = "https://api.anthropic.com/v1/code/sessions"
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "cloud-catalog")

    private let http: CloudHTTP
    private let credentials: ClaudeCredentialReading
    private let now: @Sendable () -> Date

    init(
        http: CloudHTTP = URLSessionCloudHTTP(),
        credentials: ClaudeCredentialReading = KeychainClaudeCredentialReader(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.http = http
        self.credentials = credentials
        self.now = now
    }

    // MARK: - AgentCloudCatalog

    func accessToken(for account: AgentAccount) throws -> CloudAccessToken {
        let stored: CloudAccessToken?
        do {
            stored = try credentials.token(forConfigHome: account.home, isBuiltIn: account.isBuiltIn)
        } catch let error as KeychainClaudeCredentialReader.KeychainError {
            let why = error.status.map { "security exited \($0)" } ?? "security timed out"
            Self.logger.error("keychain refused the token read: \(why, privacy: .public)")
            throw CloudCatalogError.keychainDenied
        }
        guard let token = stored else { throw CloudCatalogError.tokenMissing }
        if let expiry = token.expiresAt, expiry < now() { throw CloudCatalogError.tokenExpired }
        return token
    }

    func sessions(page: CloudPageToken?, token: CloudAccessToken) async throws -> CloudSessionPage {
        let root = try await fetch(Self.url(Self.base, limit: 100, cursor: page), token: token)
        let rows = root["data"] as? [[String: Any]] ?? []
        return CloudSessionPage(
            sessions: rows.compactMap(Self.summary(from:)),
            next: Self.nextCursor(root))
    }

    func messages(
        of session: CloudSessionID, token: CloudAccessToken, afterSequence: Int?
    ) async throws -> [CloudIndexedMessage] {
        var kept: [CloudIndexedMessage] = []
        var cursor: CloudPageToken?
        var pages = 0
        repeat {
            let url = Self.url("\(Self.base)/\(Self.pathComponent(session.rawValue))/events", limit: 500, cursor: cursor)
            let root = try await fetch(url, token: token)
            pages += 1
            for event in root["data"] as? [[String: Any]] ?? [] {
                guard let sequence = Self.sequence(event["sequence_num"]) else { continue }
                if let afterSequence, sequence <= afterSequence { return kept.sorted { $0.sequence < $1.sequence } }
                if let message = Self.message(from: event, sequence: sequence) { kept.append(message) }
            }
            cursor = try CloudPageToken.advance(from: cursor, to: Self.nextCursor(root), pages: pages)
        } while cursor != nil
        return kept.sorted { $0.sequence < $1.sequence }
    }

    func teleportCommand(_ session: CloudSessionID, localID: UUID, flags: [String]) -> String {
        var parts = ["claude", "--teleport", session.rawValue, "--session-id", localID.uuidString.lowercased()]
        parts += flags.map(ClaudeFlagQuoting.quoteIfNeeded)
        return parts.joined(separator: " ") + "\n"
    }

    // MARK: - Request

    /// A query value's allowed characters: `urlQueryAllowed` less the ones that mean something
    /// inside a query. `URLQueryItem` leaves `+` raw, which a server reads as a space.
    private static let queryValueAllowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&="))

    private static func url(_ base: String, limit: Int, cursor: CloudPageToken?) -> URL {
        var components = URLComponents(string: base)!
        components.percentEncodedQueryItems = [URLQueryItem(name: "limit", value: String(limit))]
            + (cursor.map {
                [URLQueryItem(name: "cursor", value: $0.rawValue.addingPercentEncoding(withAllowedCharacters: queryValueAllowed))]
            } ?? [])
        return components.url!
    }

    private static func pathComponent(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/")))
            ?? text
    }

    /// What a session id the API mints looks like (`cse_…`). Anything else is dropped at
    /// decode: the id goes into a URL path and onto a `claude --teleport` command line.
    static func isWellFormedID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") }
    }

    private func fetch(_ url: URL, token: CloudAccessToken) async throws -> [String: Any] {
        let (data, status) = try await http.get(url, headers: [
            "Authorization": "Bearer \(token.value)",
            "anthropic-version": "2023-06-01",
            "Content-Type": "application/json",
        ])
        switch status {
        case 200..<300: break
        case 401, 403: throw CloudCatalogError.unauthorized
        default: throw CloudCatalogError.http(status)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { throw CloudCatalogError.decoding("response is not a JSON object") }
        return root
    }

    private static func nextCursor(_ root: [String: Any]) -> CloudPageToken? {
        (root["next_cursor"] as? String).map(CloudPageToken.init(rawValue:))
    }

    // MARK: - Decoding

    private static func summary(from row: [String: Any]) -> CloudSessionSummary? {
        guard let id = row["id"] as? String, isWellFormedID(id) else { return nil }
        let config = row["config"] as? [String: Any] ?? [:]
        let sources = config["sources"] as? [[String: Any]] ?? []
        let gitInfos = (config["outcomes"] as? [[String: Any]] ?? []).compactMap { $0["git_info"] as? [String: Any] }
        let git = sources.first { $0["type"] as? String == "git_repository" }
        let repo = gitInfos.compactMap { $0["repo"] as? String }.first?.lowercased()
            ?? (git?["url"] as? String).flatMap(repo(fromSourceURL:))
        let created = date(row["created_at"] as? String)
        return CloudSessionSummary(
            id: CloudSessionID(rawValue: id),
            title: row["title"] as? String ?? "",
            repo: repo,
            branch: gitInfos.compactMap { ($0["branches"] as? [String])?.first }.first,
            baseRevision: sources.compactMap { $0["revision"] as? String }.first,
            state: state(row),
            createdAt: created ?? Date(timeIntervalSince1970: 0),
            updatedAt: date(row["updated_at"] as? String) ?? created ?? Date(timeIntervalSince1970: 0),
            origin: config["origin"] as? String)
    }

    private static func state(_ row: [String: Any]) -> CloudSessionState {
        // Archived sessions keep `status_bucket == "completed"`, so `status` is checked first.
        if row["status"] as? String == "archived" { return .archived }
        switch row["worker_status"] as? String {
        case "running": return .running
        case "requires_action": return .needsInput
        default: break
        }
        switch row["status_bucket"] as? String {
        case "completed": return .completed
        case "failed": return .failed
        default: break
        }
        return row["worker_status"] as? String == "idle" ? .idle : .unknown
    }

    /// "owner/name", lowercased, from `https://host/owner/name(.git)` or `git@host:owner/name(.git)`.
    static func repo(fromSourceURL url: String) -> String? {
        var path = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = path.range(of: "://") {
            path = String(path[range.upperBound...])
            guard let slash = path.firstIndex(of: "/") else { return nil }
            path = String(path[path.index(after: slash)...])
        } else if let colon = path.firstIndex(of: ":"), path.contains("@") {
            path = String(path[path.index(after: colon)...])
        } else {
            return nil
        }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        return parts.suffix(2).joined(separator: "/").lowercased()
    }

    /// The API spells `sequence_num` as a string; accept a number too.
    private static func sequence(_ value: Any?) -> Int? {
        if let text = value as? String { return Int(text) }
        return (value as? NSNumber)?.intValue
    }

    /// One message per user/assistant event: the payload has a local transcript row's shape, so
    /// `TranscriptExtractor` decides what text survives.
    private static func message(from event: [String: Any], sequence: Int) -> CloudIndexedMessage? {
        guard let type = event["event_type"] as? String, type == "user" || type == "assistant",
              let payload = event["payload"] as? [String: Any]
        else { return nil }
        let rows = TranscriptExtractor.messages(inObject: payload, conversationID: "", offset: sequence)
        guard let first = rows.first else { return nil }
        return CloudIndexedMessage(
            sequence: sequence, role: first.role,
            text: rows.map(\.text).joined(separator: "\n\n"),
            timestamp: first.timestamp ?? date(event["created_at"] as? String))
    }

    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
