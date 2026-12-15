import Foundation

/// The tab that is already open when "Do you write code?" is answered.
extension SessionStore {
    /// Gives a person who answered "No" or "A little" a guided tab to type into.
    ///
    /// The first tab is launched inside the store's initializer, before the question is on screen,
    /// and the guide pack, the permission mode and the guide's variables are fixed when a tab is
    /// launched. Left alone it stayed a developer's tab for good, since its shell outlives the app.
    ///
    /// An untouched tab is replaced. One that was used is kept, with the guided tab beside it.
    func guideFirstTab() {
        guard let first = selectedSessionID.flatMap({ session(for: $0) }) ?? repos.lazy.flatMap(\.sessions).first,
              preferences?.isGuided(project: first.workingDirectory) ?? false,
              let index = repos.lazy.compactMap({ $0.sessions.firstIndex { $0.id == first.id } }).first
        else { return }
        let used = isInUse(first)
        // Opened before the other one closes, so a terminal that cannot be made costs no tab.
        let guided = newSession(in: URL(fileURLWithPath: first.workingDirectory, isDirectory: true), at: index + 1)
        guard !used, sessionExists(guided.id) else { return }
        // Not offered to a reopen: the person never used it, and would get the unguided tab back.
        closeSession(first.id, recordingHistory: false)
    }

    /// Whether closing the tab could lose something: a turn (claude writes its transcript at the
    /// first one), a prompt on its way from a phone, or a command the person started in its shell.
    private func isInUse(_ tab: Session) -> Bool {
        guard tab.agent == .claude, !hasQueuedPrompt(for: tab.id),
              !transcriptFileExists(expectedTranscriptURL(for: tab, cwd: tab.transcriptDirectory)) else { return true }
        guard let daemon = daemonControl.daemonPID(tab.id) else { return false }
        return AgentProcessProbe(inspector: processInspector).runsMore(than: tab.agent, under: daemon)
    }
}
