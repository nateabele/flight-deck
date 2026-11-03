import Foundation
import IntakeKit

/// Moves one tab's conversation from one account's home into another's, so the agent's own
/// resume finds it there. What a smart-sleep thaw needs to roll a conversation off a spent
/// account (`SessionStore.rollOver`), what `/switch-account` does, and what resuming a search
/// result does when its owner is spent (`SessionStore.openConversation`): every agent keeps its
/// transcripts inside the home its account variable names, so resuming the same id under the
/// next account's home finds nothing — and claude's and grok's resume commands then fall
/// through to a FRESH session under the same id, losing the conversation without an error
/// anywhere.
///
/// **A move, never a copy, once it is finished.** Copies left a stale twin in the old home on
/// every rollover. Search then matched both, and resuming the wrong one, or resuming under
/// a third account, opened an empty tab (the "Bend Ideas" conversation, 2026-11-02). So the move
/// has two halves:
/// - `transfer` stages a copy in the new home while the old agent may still be running. A
///   failure here leaves the conversation where it was, untouched, and the old agent alive.
/// - `retireSource` finishes it once nothing writes the source any more: the source replaces
///   the staged copy (it carries whatever the old agent wrote after the copy) and is gone from
///   the old home. After it, exactly one copy exists.
/// `moveNow` is both halves at once, for a conversation that no process is writing.
///
/// Probed 2026-10-09 (`.superpowers/round2-sleep-lease-rollover-REPORT.md`): claude 2.1.295
/// resumed a copied transcript under a second signed-in home with full context; codex-cli
/// 0.160.0's app-server and `exec resume` found a copied rollout in a home whose state database
/// had never seen the thread; grok 1.0.30 found a copied session directory by id; OpenCode
/// 1.18.34 imported an exported session into a second data root, and that root's running server
/// served it at once.
protocol AgentConversationTransfer {
    /// Stages a copy of `session`'s conversation from the home `from` into the home `to`, and
    /// returns the session as the resumed tab must carry it (a transcript path that names a file
    /// under `to`, for the agents that store one). A conversation that never wrote anything has
    /// nothing to carry and comes back unchanged: its resume starts fresh under the same id in
    /// either home. Throws when there IS a conversation and it could not be copied — the caller
    /// then leaves the agent where it is rather than resume it somewhere it cannot be found.
    func transfer(_ session: Session, from: URL, to: URL) async throws -> Session

    /// Finishes a move `transfer` staged. Call it only after the agent that wrote the source has
    /// exited. Returns the transcript files that changed path, so the search index can follow
    /// them (`SearchIndex.recordMove`). Returns an empty list when the source is already gone.
    /// Throws when the source could not be removed. The staged copy is then still the one the
    /// new agent resumes, and the caller must report the duplicate left in `from`.
    func retireSource(_ session: Session, from: URL, to: URL) async throws -> [MovedTranscript]

    /// The whole move, done synchronously, for a conversation no process is writing: what a
    /// search result's resume needs, which files its tab in the same call. Returns nil when
    /// this agent can only move through a process it must wait for (OpenCode's export and
    /// import). The caller then resumes in the owner's home instead of switching accounts.
    func moveNow(_ session: Session, from: URL, to: URL) throws -> (session: Session, moved: [MovedTranscript])?
}

/// One transcript file a move relocated: what the search index re-points its rows from and to.
struct MovedTranscript: Equatable, Sendable {
    let from: String
    let to: String
}

enum ConversationTransferError: Error, Equatable {
    /// OpenCode names its session in the tab's transcript path; a tab with none cannot say
    /// which session to export.
    case unknownSession
    /// A step of the copy failed; the message says which.
    case failed(String)
}

/// Copy and move helpers every file-based conformer shares.
enum TransferFiles {
    /// Replaces `destination` with a copy of `source` (a file or a directory), creating the
    /// parent. Replacing rather than merging: a conversation that rolled A → B → A finds B's
    /// older copy in A, and the newer one is the one that must win.
    static func replace(_ destination: URL, with source: URL, skipping skip: (URL) -> Bool = { _ in false }) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDirectory) else { return }
        guard isDirectory.boolValue else { return try fm.copyItem(at: source, to: destination) }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: source.path) {
            let child = source.appendingPathComponent(name)
            if skip(child) { continue }
            try replace(destination.appendingPathComponent(name), with: child, skipping: skip)
        }
    }

    /// Moves `source` onto `destination`, replacing whatever a staged copy left there, so one
    /// copy remains. A rename when both are on one volume (every home is under `~`), and
    /// FileManager's copy-then-delete across volumes. A source that is already gone moves
    /// nothing and returns false. A move that rolls A → B → A replaces B's older copy in A.
    @discardableResult
    static func relocate(_ source: URL, to destination: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return false }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: source, to: destination)
        return true
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

/// claude: `<home>/projects/<encoded cwd>/<id>.jsonl`, plus the `<id>/` directory beside it
/// (subagent transcripts, spilled tool results). `claude --resume <id>` looks only under the
/// cwd's own project directory, so the copy keeps the directory name the source used.
struct ClaudeConversationTransfer: AgentConversationTransfer {
    func transfer(_ session: Session, from: URL, to: URL) async throws -> Session {
        guard let (source, target) = Self.locate(session, from: from, to: to) else {
            return session   // never written: nothing to carry
        }
        do {
            try TransferFiles.replace(target, with: source)
            let sidecar = Self.sidecar(of: source, session)
            if TransferFiles.exists(sidecar) {
                try TransferFiles.replace(Self.sidecar(of: target, session), with: sidecar)
            }
        } catch {
            throw ConversationTransferError.failed("copying the claude transcript: \(error.localizedDescription)")
        }
        return session
    }

    func retireSource(_ session: Session, from: URL, to: URL) async throws -> [MovedTranscript] {
        try Self.retire(session, from: from, to: to)
    }

    func moveNow(_ session: Session, from: URL, to: URL) throws -> (session: Session, moved: [MovedTranscript])? {
        (session, try Self.retire(session, from: from, to: to))
    }

    /// The source over the staged copy (or over nothing), then its sidecar.
    static func retire(_ session: Session, from: URL, to: URL) throws -> [MovedTranscript] {
        guard let (source, target) = locate(session, from: from, to: to) else { return [] }
        do {
            try TransferFiles.relocate(source, to: target)
            let sidecar = sidecar(of: source, session)
            if TransferFiles.exists(sidecar) {
                try TransferFiles.relocate(sidecar, to: self.sidecar(of: target, session))
            }
        } catch {
            throw ConversationTransferError.failed("moving the claude transcript: \(error.localizedDescription)")
        }
        return [MovedTranscript(from: source.path, to: target.path)]
    }

    /// The transcript under `from`, and where it goes under `to`, or nil when it was never
    /// written.
    static func locate(_ session: Session, from: URL, to: URL) -> (source: URL, target: URL)? {
        let id = session.pinnedConversationID.uuidString.lowercased()
        let sourceRoot = from.appendingPathComponent("projects", isDirectory: true)
        let expected = ClaudeSession.transcriptURL(sessionID: session.pinnedConversationID,
                                                   workingDirectory: session.transcriptDirectory,
                                                   projectsRoot: sourceRoot)
        let source: URL
        if TransferFiles.exists(expected) {
            source = expected
        } else if let found = find("\(id).jsonl", under: sourceRoot) {
            source = found
        } else {
            return nil
        }
        let directory = source.deletingLastPathComponent().lastPathComponent
        let target = to.appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(directory, isDirectory: true)
            .appendingPathComponent("\(id).jsonl")
        return (source, target)
    }

    static func sidecar(of transcript: URL, _ session: Session) -> URL {
        transcript.deletingLastPathComponent()
            .appendingPathComponent(session.pinnedConversationID.uuidString.lowercased(), isDirectory: true)
    }

    /// `projects/*/<name>`: a conversation resumed from another directory keeps the project
    /// directory it was born in.
    static func find(_ name: String, under root: URL) -> URL? {
        let dirs = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return dirs.lazy.map { root.appendingPathComponent($0).appendingPathComponent(name) }
            .first(where: TransferFiles.exists)
    }
}

/// codex: the rollout under `<home>/sessions/YYYY/MM/DD/`, which `codex resume <id>` and the
/// app-server's `thread/read` both find by scanning when the home's state database has never
/// seen the thread (probed), plus the thread's line in `session_index.jsonl` so its name
/// travels too. The tab's `transcriptPath` is repointed at the copy: it is what the rollout
/// watcher tails.
///
/// The old home's state database keeps its row for the thread after the move. Flight Deck
/// does not edit codex's database. The row points at a rollout that is gone, so codex cannot
/// resume the thread there, and no search reads that database.
struct CodexConversationTransfer: AgentConversationTransfer {
    func transfer(_ session: Session, from: URL, to: URL) async throws -> Session {
        guard let (source, destination) = Self.locate(session, from: from, to: to) else {
            return session   // never got past the trust prompt: codex wrote no rollout
        }
        let id = session.pinnedConversationID.uuidString.lowercased()
        do {
            try TransferFiles.replace(destination, with: source)
            try Self.carryIndexLines(for: id, from: from, to: to)
        } catch {
            throw ConversationTransferError.failed("copying the codex rollout: \(error.localizedDescription)")
        }
        var moved = session
        moved.transcriptPath = destination.path
        return moved
    }

    func retireSource(_ session: Session, from: URL, to: URL) async throws -> [MovedTranscript] {
        try Self.retire(session, from: from, to: to).moved
    }

    func moveNow(_ session: Session, from: URL, to: URL) throws -> (session: Session, moved: [MovedTranscript])? {
        try Self.retire(session, from: from, to: to)
    }

    static func retire(_ session: Session, from: URL, to: URL) throws -> (session: Session, moved: [MovedTranscript]) {
        guard let (source, destination) = locate(session, from: from, to: to) else { return (session, []) }
        let id = session.pinnedConversationID.uuidString.lowercased()
        do {
            try TransferFiles.relocate(source, to: destination)
            try carryIndexLines(for: id, from: from, to: to)
            try dropIndexLines(for: id, in: from)
        } catch {
            throw ConversationTransferError.failed("moving the codex rollout: \(error.localizedDescription)")
        }
        var moved = session
        moved.transcriptPath = destination.path
        return (moved, [MovedTranscript(from: source.path, to: destination.path)])
    }

    /// The rollout under `from`, and where it goes under `to`: the same dated directory,
    /// `YYYY/MM/DD/rollout-…-<id>.jsonl`. nil when codex wrote none.
    static func locate(_ session: Session, from: URL, to: URL) -> (source: URL, destination: URL)? {
        let id = session.pinnedConversationID.uuidString.lowercased()
        let sourceSessions = from.appendingPathComponent("sessions", isDirectory: true)
        let source: URL
        if let path = session.transcriptPath, path.hasPrefix(sourceSessions.path + "/"),
           TransferFiles.exists(URL(fileURLWithPath: path)) {
            source = URL(fileURLWithPath: path)
        } else if let found = findRollout(id, under: sourceSessions) {
            source = found
        } else {
            return nil
        }
        let destination = source.pathComponents.suffix(4).reduce(to.appendingPathComponent("sessions", isDirectory: true)) {
            $0.appendingPathComponent($1)
        }
        return (source, destination)
    }

    static func findRollout(_ id: String, under root: URL) -> URL? {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in walker where url.lastPathComponent.hasSuffix("-\(id).jsonl") { return url }
        return nil
    }

    /// Appends the thread's `session_index.jsonl` lines (its names) to the destination's,
    /// unless they are already there.
    static func carryIndexLines(for id: String, from: URL, to: URL) throws {
        let source = from.appendingPathComponent("session_index.jsonl")
        guard let text = try? String(contentsOf: source, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n").map(String.init).filter { $0.contains("\"\(id)\"") }
        guard !lines.isEmpty else { return }
        let destination = to.appendingPathComponent("session_index.jsonl")
        let existing = (try? String(contentsOf: destination, encoding: .utf8)) ?? ""
        let missing = lines.filter { !existing.contains($0) }
        guard !missing.isEmpty else { return }
        var joined = existing
        if !joined.isEmpty, !joined.hasSuffix("\n") { joined += "\n" }
        joined += missing.joined(separator: "\n") + "\n"
        try joined.write(to: destination, atomically: true, encoding: .utf8)
    }

    /// Removes the thread's lines from `home`'s `session_index.jsonl`. Without this, the old
    /// home would still name a thread whose rollout has moved away.
    static func dropIndexLines(for id: String, in home: URL) throws {
        let file = home.appendingPathComponent("session_index.jsonl")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let kept = lines.filter { !$0.contains("\"\(id)\"") }
        guard kept.count != lines.count else { return }
        try kept.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}

/// grok: the whole `<home>/sessions/<encoded cwd>/<id>/` directory — `chat_history.jsonl` is
/// the model's context, `updates.jsonl` the transcript the tab reads. `grok -r <id>` finds a
/// session by id under any directory (facts §0.6). Lock files are left behind on the staged
/// copy and deleted after the final move: they belong to a process that is gone by then.
struct GrokConversationTransfer: AgentConversationTransfer {
    func transfer(_ session: Session, from: URL, to: URL) async throws -> Session {
        guard let (source, destination) = Self.locate(session, from: from, to: to) else { return session }
        do {
            try TransferFiles.replace(destination, with: source, skipping: { $0.pathExtension == "lock" })
        } catch {
            throw ConversationTransferError.failed("copying the grok session: \(error.localizedDescription)")
        }
        return session
    }

    func retireSource(_ session: Session, from: URL, to: URL) async throws -> [MovedTranscript] {
        try Self.retire(session, from: from, to: to)
    }

    func moveNow(_ session: Session, from: URL, to: URL) throws -> (session: Session, moved: [MovedTranscript])? {
        (session, try Self.retire(session, from: from, to: to))
    }

    static func retire(_ session: Session, from: URL, to: URL) throws -> [MovedTranscript] {
        guard let (source, destination) = locate(session, from: from, to: to) else { return [] }
        do {
            try TransferFiles.relocate(source, to: destination)
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: destination.path)) ?? [] where name.hasSuffix(".lock") {
                try? fm.removeItem(at: destination.appendingPathComponent(name))
            }
        } catch {
            throw ConversationTransferError.failed("moving the grok session: \(error.localizedDescription)")
        }
        return [MovedTranscript(from: source.appendingPathComponent(GrokSessionFiles.transcriptName).path,
                                to: destination.appendingPathComponent(GrokSessionFiles.transcriptName).path)]
    }

    static func locate(_ session: Session, from: URL, to: URL) -> (source: URL, destination: URL)? {
        guard let source = GrokSessionFiles.existingSessionDirectory(
            root: GrokSessionFiles.sessionsRoot(home: from), conversationID: session.pinnedConversationID)
        else { return nil }
        let destination = GrokSessionFiles.sessionsRoot(home: to)
            .appendingPathComponent(source.deletingLastPathComponent().lastPathComponent, isDirectory: true)
            .appendingPathComponent(source.lastPathComponent, isDirectory: true)
        return (source, destination)
    }
}

/// OpenCode: its sessions are rows in one SQLite database per data root, so the copy is
/// OpenCode's own `export` from the old root and `import` into the new one. `import` stamps the
/// session with the directory it runs in (probed), so it runs in the tab's. The tab's
/// transcript path is the mirror Flight Deck keeps per database, so it is recomputed for the
/// new one. The move finishes with `opencode session delete` in the old root.
///
/// `moveNow` answers nil: export, import and delete are processes the caller would have to
/// wait for, and a search result's resume files its tab synchronously.
struct OpenCodeConversationTransfer: AgentConversationTransfer {
    /// Runs `opencode <arguments>` with `XDG_DATA_HOME` = the data root, in `directory`, and
    /// returns its standard output. Throws on a non-zero exit.
    typealias Run = (_ arguments: [String], _ dataHome: URL, _ directory: URL) async throws -> Data

    var run: Run = OpenCodeConversationTransfer.live
    var mirrorRoot: URL = OpenCodeMirror.defaultRoot

    func transfer(_ session: Session, from: URL, to: URL) async throws -> Session {
        guard let sessionID = OpenCodeIdentity.sessionID(
            fromTranscript: session.transcriptPath.map { URL(fileURLWithPath: $0) })
        else { throw ConversationTransferError.unknownSession }
        let directory = URL(fileURLWithPath: session.transcriptDirectory, isDirectory: true)
        let exported = try await run(["export", sessionID], from, directory)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-opencode-\(sessionID)-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try exported.write(to: file)
        _ = try await run(["import", file.path], to, directory)
        guard let database = OpenCodeMirror.databaseURL(home: to) else {
            throw ConversationTransferError.failed("OpenCode imported the session, but no database was found under \(to.path)")
        }
        var moved = session
        moved.transcriptPath = OpenCodeMirror.url(forSession: sessionID, database: database, root: mirrorRoot).path
        return moved
    }

    /// `session delete` in the old root. Rows the old agent wrote after the export are lost.
    /// A thaw or `/switch-account` moves only an idle agent, so there are normally none.
    func retireSource(_ session: Session, from: URL, to: URL) async throws -> [MovedTranscript] {
        guard let old = session.transcriptPath,
              let sessionID = OpenCodeIdentity.sessionID(fromTranscript: URL(fileURLWithPath: old))
        else { throw ConversationTransferError.unknownSession }
        let directory = URL(fileURLWithPath: session.transcriptDirectory, isDirectory: true)
        _ = try await run(["session", "delete", sessionID], from, directory)
        guard let database = OpenCodeMirror.databaseURL(home: to) else { return [] }
        let new = OpenCodeMirror.url(forSession: sessionID, database: database, root: mirrorRoot).path
        return new == old ? [] : [MovedTranscript(from: old, to: new)]
    }

    func moveNow(_ session: Session, from: URL, to: URL) throws -> (session: Session, moved: [MovedTranscript])? { nil }

    static let live: Run = { arguments, dataHome, directory in
        let executable = try await OpenCodeServer.locate()
        return try await Task.detached {
            var environment = LoginShellPath.repairing()
            environment[OpenCodeProfile.homeEnvironmentKey] = dataHome.path
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = directory
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw ConversationTransferError.failed("opencode \(arguments.first ?? "") exited \(process.terminationStatus)")
            }
            return data
        }.value
    }
}
