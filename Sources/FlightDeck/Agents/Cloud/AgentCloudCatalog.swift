import Foundation

/// A cloud session's id as the API spells it (`cse_…`).
struct CloudSessionID: Hashable, Codable, Sendable, RawRepresentable {
    let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }

    /// The last eight characters, lowercased: what a person can read out or paste, and what
    /// the teleport command's local session id is matched against.
    var shortID: String { String(rawValue.suffix(8)).lowercased() }
}

enum CloudSessionState: String, Codable, Sendable {
    case running, idle, needsInput, completed, archived, failed, unknown
}

struct CloudSessionSummary: Equatable, Sendable {
    let id: CloudSessionID
    let title: String
    /// "owner/name", lowercased.
    let repo: String?
    let branch: String?
    let baseRevision: String?
    let state: CloudSessionState
    let createdAt: Date
    let updatedAt: Date
    let origin: String?
}

/// The opaque cursor the API returns as `next_cursor`.
struct CloudPageToken: Equatable, Sendable {
    let rawValue: String
}

struct CloudSessionPage: Equatable, Sendable {
    let sessions: [CloudSessionSummary]
    /// nil on the last page.
    let next: CloudPageToken?
}

struct CloudIndexedMessage: Equatable, Sendable {
    let sequence: Int
    let role: IndexedMessage.Role
    let text: String
    let timestamp: Date?
}

enum CloudCatalogError: Error, Equatable {
    case tokenMissing
    case tokenExpired
    case unauthorized
    case http(Int)
    case decoding(String)
}

/// **What an agent with a cloud offers ⌘K: its sessions, their messages, and the command that
/// brings one local.** Reached through `AgentID.cloudCatalog`; see `AgentAdapter.cloudCatalog`.
protocol AgentCloudCatalog: Sendable {
    func sessions(for account: AgentAccount, page: CloudPageToken?) async throws -> CloudSessionPage

    /// Oldest first; `afterSequence` limits the answer to messages past that sequence.
    func messages(
        of session: CloudSessionID, for account: AgentAccount, afterSequence: Int?
    ) async throws -> [CloudIndexedMessage]

    func teleportCommand(_ session: CloudSessionID, localID: UUID, flags: [String]) -> String
}
