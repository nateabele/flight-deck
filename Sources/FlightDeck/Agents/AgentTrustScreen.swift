import Foundation

/// **An agent's folder-trust screen: how to recognise it from the terminal alone, and how it is
/// answered.**
///
/// Every agent that gates a folder asks before it has written a status file, a hook or a
/// transcript, so a tab sitting on that screen has nothing to say for itself — no activity, no
/// transcript for `flightdeck prompt` to read. The screen is the only witness, and this is the
/// per-agent grammar for reading it. The store's machinery (the `waiting` status, the card, the
/// answer) is agent-neutral and rides on `ScreenPromptReader.WorkspaceTrust`, which says in its
/// own fields how this agent wants to be answered (`keys`).
///
/// `nil` on an adapter (`AgentAdapter.trustScreen`) means the agent has no screen this build can
/// read, and a tab on it stays as unnamed as it always was.
protocol AgentTrustScreen: Sendable {
    /// The trust screen `viewport` shows, or nil for anything else. **Fails toward nothing**: a
    /// screen this cannot read fully produces no card, never a guess.
    func read(inViewport viewport: String) -> ScreenPromptReader.WorkspaceTrust?
}

/// claude's, unchanged: `ScreenPromptReader.workspaceTrust`, answered by arrow keys and Return.
struct ClaudeTrustScreen: AgentTrustScreen {
    func read(inViewport viewport: String) -> ScreenPromptReader.WorkspaceTrust? {
        ScreenPromptReader.workspaceTrust(inViewport: viewport)
    }
}

/// grok's: `GrokScreen.folderTrust`, answered by the key each row prints.
struct GrokTrustScreen: AgentTrustScreen {
    func read(inViewport viewport: String) -> ScreenPromptReader.WorkspaceTrust? {
        GrokScreen.folderTrust(inViewport: viewport)
    }
}
