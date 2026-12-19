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
    ///
    /// The first tab is in the home folder, which is no place for a product: the brief went to `~/.guide`,
    /// the next product's went over it, and every file edit waited for the person. So the guided tab opens in
    /// a folder of its own, as its own project.
    func guideFirstTab() {
        guard let first = selectedSessionID.flatMap({ session(for: $0) }) ?? repos.lazy.flatMap(\.sessions).first,
              preferences?.isGuided(project: first.workingDirectory) ?? false,
              let project = repos.first(where: { $0.sessions.contains { $0.id == first.id } }),
              let index = project.sessions.firstIndex(where: { $0.id == first.id })
        else { return }
        let used = isInUse(first)
        let product = project.url.resolvingSymlinksInPath().path == homeFolder.resolvingSymlinksInPath().path
            ? makeProductFolder() : nil
        // Opened before the other one closes, so a terminal that cannot be made costs no tab.
        let guided = product.map { newSession(in: $0) } ?? newSession(in: project.url, at: index + 1)
        guard sessionExists(guided.id) else {
            // `rmdir` takes nothing but an empty folder.
            if let product { rmdir(product.path) }
            return
        }
        if let product {
            knownProjects?.record(product.path)
            madeFolders.insert(product.resolvingSymlinksInPath().path)
        }
        guard !used else { return }
        // Not offered to a reopen: the person never used it, and would get the unguided tab back.
        if product != nil, project.sessions.count == 1 {
            closeProject(project.id, recordingHistory: false)
        } else {
            closeSession(first.id, recordingHistory: false)
        }
    }

    /// A new `~/Products/First product`, or the next name nothing has; a plain folder, with no repository.
    /// Never one that was there before, which may hold another product. Nil when it cannot be made.
    private func makeProductFolder() -> URL? {
        let products = homeFolder.appendingPathComponent("Products", isDirectory: true), files = FileManager.default
        do {
            try files.createDirectory(at: products, withIntermediateDirectories: true)
            for number in 1...99 {
                let name = number == 1 ? "First product" : "First product \(number)"
                let folder = products.appendingPathComponent(name, isDirectory: true)
                if files.fileExists(atPath: folder.path) { continue }
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            }
        } catch { NSLog("[SessionStore] could not make a folder for the first product: \(error)") }
        return nil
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
