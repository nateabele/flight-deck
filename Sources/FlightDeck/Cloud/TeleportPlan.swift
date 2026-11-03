import Foundation

/// Everything needed to bring one Claude Code Web session to this Mac as a tab.
///
/// Built by ⌘K activation planning from a cloud search result and handed to
/// `SessionStore.openTeleport`.
struct TeleportPlan: Equatable, Sendable {
    let cloudID: CloudSessionID
    /// The account that owns the session: an `AgentAccount.id.uuidString`, or
    /// `SessionStore.builtInClaudeAccountID` for the built-in home.
    let accountID: String
    let title: String
    /// `owner/name`, as `CheckoutRegistry.normalizedRepo` produces it.
    let repo: String
    let branch: String?
    /// The matched local checkout, or nil when no checkout matched and a folder picker is
    /// needed.
    let checkout: String?
}

/// Why `SessionStore.openTeleport` opened nothing.
enum TeleportFailure: Error, Equatable {
    /// No live account has the plan's `accountID`.
    case accountUnavailable
    /// The worktree could not be created; the message says why.
    case worktree(String)
    /// The tab could not be started.
    case launch
}
