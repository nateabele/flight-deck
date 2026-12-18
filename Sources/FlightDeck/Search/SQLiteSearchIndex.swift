import FleetKit
import Foundation
import SQLite3

/// FTS5 over conversation text.
///
/// **Why SQLite rather than an index of our own.** `snippet()` returns exactly the
/// two-line, term-marked extract the overlay row is specified to show, `bm25()` ranks, and
/// prefix queries work — all of it battle-tested, all of it in the system library, no
/// dependency to vendor. The alternative was roughly six hundred lines of tokenizer,
/// postings list, prefix walk and snippet extraction, every one of them easy to get subtly
/// wrong and none of them this app's business.
///
/// **Why the file is disposable.** It is a cache of data that lives in `~/.claude/projects`,
/// never a source of truth. So the entire migration and corruption story is "delete it and
/// rebuild", which is what `schemaVersion` and the open path below implement. Anything that
/// made this file precious would be a design error. The one table a rebuild cannot derive,
/// `transcript_move`, is a log rather than state anything depends on, and `init` copies it
/// into the rebuilt file.
///
/// This is the only file in the app that sees a `sqlite3*`.
final class SQLiteSearchIndex: SearchIndex {
    /// Bump on any schema change. A mismatch deletes the file — see `init`.
    ///
    /// Also bump when `TranscriptExtractor` starts reading records it used to skip: the
    /// builder resumes each transcript from its stored offset, so lines already indexed are
    /// never read again and the new rule would reach only text written after the upgrade.
    /// 4 is that case — mid-turn messages (`queued_command` attachments). 5 adds the cloud
    /// session tables. 6 adds each source's account home, conversation and mtime (which
    /// copy of a conversation is current, and whose home it is in) and the `transcript_move`
    /// log.
    static let schemaVersion = 6

    /// SQLite's own "copy this string, I may free it" sentinel. It is a `#define` casting
    /// -1 to a function pointer, which does not survive into Swift, so it is respelled here.
    /// Without it every bound string is treated as `STATIC` and SQLite reads freed memory.
    private static let transient = unsafeBitCast(
        -1, to: sqlite3_destructor_type.self
    )

    private var db: OpaquePointer?

    /// Serialises exactly the `BEGIN IMMEDIATE ... COMMIT` spans: the body of `ingest`, the
    /// delete loop in `prune`, and every multi-statement cloud write (through `transaction`). Nothing else takes it — `setConversationName` writes
    /// outside it, and `prune`'s two `SELECT`s that build `doomed` run outside it too, so a
    /// concurrent `ingest` can change what they're computed against. Neither is a lock gap
    /// to close: `setConversationName` is a single autocommit statement SQLite already
    /// serialises internally, and a `doomed` set computed a moment stale just self-heals on
    /// the next `prune` pass. Widening the lock to cover them would be solving a problem
    /// that does not exist; if a future write here stops self-healing, it needs the lock too.
    ///
    /// Three writers reach this class now: `SearchIndexBuilder`, backfilling from its own
    /// actor, and `ClaudeRuntime` and `CodexRuntime`'s live `onMessages` hooks, both ingesting
    /// from the main actor as a session streams. `SQLITE_OPEN_FULLMUTEX` (see `open`) makes
    /// any *one* sqlite3 API call safe to issue from any of those threads, but `BEGIN
    /// IMMEDIATE ... COMMIT` below is many calls treated as one unit — without this lock, one
    /// writer's `BEGIN IMMEDIATE` landing while another's transaction is still open fails with
    /// "cannot start a transaction within a transaction", which the `try?` at every call site
    /// swallows. That is silent loss, not corruption: SQLite still has exactly one open
    /// transaction on the handle, belonging to whichever writer got there first, and the
    /// failed writer's entire batch — none of it, since the failure is at `BEGIN` itself,
    /// before any row is written — never lands. See
    /// `testConcurrentIngestsDoNotLoseEachOthersMessages`.
    private let transactionLock = NSLock()

    struct Failure: Error { let message: String }

    init(at url: URL) throws {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        // Two attempts, deliberately. A file that is corrupt, truncated, or written by an
        // older schema is discarded and rebuilt rather than reported: the index holds
        // nothing that is not derivable from transcripts on disk, so losing it costs one
        // backfill and never costs data.
        //
        // The one exception is `transcript_move`: the move log is a record of what Flight Deck
        // did, not something a re-walk can derive, so its rows are read out of the old file
        // first (when it opens at all) and written back into the new one.
        if try (try? open(url)) == nil || !isCurrentSchema() {
            let carried = (try? readMoves(where: nil, binding: nil)) ?? []
            close()
            try? FileManager.default.removeItem(at: url)
            try open(url)
            try createSchema()
            for move in carried { try? insertMove(move) }
        }
        try? capOverlongNames()
        try? addActivityIndex()
    }

    /// The covering index `conversationActivity()` scans. Added in place on every open rather
    /// than by bumping `schemaVersion`, for `capOverlongNames`'s reason: a rebuild re-reads
    /// every transcript, and this is one derived index (about 70ms to build once on a
    /// 90k-message index). `IF NOT EXISTS` makes every later open a no-op.
    private func addActivityIndex() throws {
        try exec(
            "CREATE INDEX IF NOT EXISTS message_by_conversation_time ON message(conversation_id, timestamp)"
        )
    }

    /// Trims names stored before `SearchIndexBuilder` cut corpus fallbacks with `fallbackName`.
    ///
    /// Only names longer than `AgentTitle.maxLength` are touched: no rename and no claude
    /// title can be that long, so such a name can only be an uncut first message. In place
    /// rather than by bumping `schemaVersion`, because a rebuild re-reads every transcript —
    /// hundreds of megabytes — to fix a handful of rows. Idempotent: once cut, a name is 100
    /// characters and never selected again, so running on every open costs one indexless
    /// scan of a table of a few hundred rows.
    private func capOverlongNames() throws {
        let select = try prepare(
            "SELECT conversation_id, name FROM conversation WHERE length(name) > \(AgentTitle.maxLength)"
        )
        var overlong: [(id: String, name: String)] = []
        while sqlite3_step(select) == SQLITE_ROW {
            overlong.append((text(select, 0), text(select, 1)))
        }
        sqlite3_finalize(select)

        for row in overlong {
            guard let name = Self.fallbackName(row.name) else { continue }
            let update = try prepare("UPDATE conversation SET name = ? WHERE conversation_id = ?")
            bind(update, 1, name)
            bind(update, 2, row.id)
            let done = sqlite3_step(update) == SQLITE_DONE
            sqlite3_finalize(update)
            guard done else { throw failure() }
        }
    }

    deinit { close() }

    // MARK: - Ingest

    func ingest(_ messages: [IndexedMessage], for ref: TranscriptRef, offset: UInt64?) throws {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            // A restart from byte 0 means the transcript was replaced under the same path.
            // Its old rows describe a file that no longer exists, so they are dropped rather
            // than appended to — otherwise every message in the replacement is doubled. A
            // nil offset (live ingest) must NOT trigger this: it carries no read position at
            // all, so treating it as "0" would wipe out everything the backfill has indexed.
            if offset == .some(0) { try deleteRows(forSource: ref.url.path) }

            // OR IGNORE: backfill and live ingest can both cover the same appended bytes, and
            // `message_identity` (source, timestamp, text) is what makes that overlap a no-op
            // instead of a duplicate row.
            let insert = try prepare("""
                INSERT OR IGNORE INTO message(conversation_id, project_path, role, kind, timestamp, text, source, offset)
                VALUES (?, ?, ?, 'text', ?, ?, ?, ?)
                """)
            defer { sqlite3_finalize(insert) }
            let intoFTS = try prepare("INSERT INTO message_fts(rowid, text) VALUES (?, ?)")
            defer { sqlite3_finalize(intoFTS) }

            for message in messages {
                bind(insert, 1, message.conversationID)
                bind(insert, 2, ref.projectPath)
                bind(insert, 3, message.role.rawValue)
                sqlite3_bind_double(insert, 4, message.timestamp?.timeIntervalSince1970 ?? 0)
                bind(insert, 5, message.text)
                bind(insert, 6, ref.url.path)
                sqlite3_bind_int64(insert, 7, Int64(message.offset))
                guard sqlite3_step(insert) == SQLITE_DONE else { throw failure() }
                let inserted = sqlite3_changes(db) > 0
                sqlite3_reset(insert)

                // `content='message'` makes the FTS table external-content: it stores no
                // text of its own and is NOT populated by the insert above. Keeping it in
                // step by hand — rather than by triggers — is what lets one prepared
                // statement pair serve the whole batch.
                //
                // Only mirror rows that were really inserted. `INSERT OR IGNORE` leaves
                // `last_insert_rowid()` pointing at the PREVIOUS successful insert when it
                // ignores one, so mirroring unconditionally would attach a second FTS row to
                // the preceding message and return that message twice for every matching
                // search.
                if inserted {
                    sqlite3_bind_int64(intoFTS, 1, sqlite3_last_insert_rowid(db))
                    bind(intoFTS, 2, message.text)
                    guard sqlite3_step(intoFTS) == SQLITE_DONE else { throw failure() }
                    sqlite3_reset(intoFTS)
                }
            }

            // Live ingest (nil offset) must not touch the read position — see the doc
            // comment on the protocol member for why recording it would silently skip a
            // conversation's entire backfilled history.
            //
            // `INSERT OR REPLACE`, not an `ON CONFLICT DO UPDATE`, because every column here
            // is written every time: a re-walk of a file whose codex provenance changed (or
            // whose agent binding otherwise moved) must overwrite the stale value rather than
            // leave it stuck at whatever the first ingest happened to see.
            if let offset {
                //
                // `account_home` comes only from here: the backfill's walk is the one caller
                // that knows which home it found the file under.
                let source_ = try prepare(
                    "INSERT OR REPLACE INTO source(path, offset, agent, provenance, working_directory, "
                    + "conversation_id, account_home, modified) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
                )
                defer { sqlite3_finalize(source_) }
                bind(source_, 1, ref.url.path)
                sqlite3_bind_int64(source_, 2, Int64(offset))
                bind(source_, 3, ref.agent.rawValue)
                if let provenance = ref.provenance {
                    bind(source_, 4, provenance)
                } else {
                    sqlite3_bind_null(source_, 4)
                }
                bind(source_, 5, ref.workingDirectory)
                bind(source_, 6, ref.conversationID)
                bind(source_, 7, ref.accountHome.standardizedFileURL.path)
                sqlite3_bind_double(source_, 8, ref.modified.timeIntervalSince1970)
                guard sqlite3_step(source_) == SQLITE_DONE else { throw failure() }
            } else {
                // A nil offset means "no read position to report", not "no metadata to
                // report" — `ref.agent`, `ref.provenance` and `ref.workingDirectory` are
                // known the moment a tab attaches, regardless of how far its watcher has
                // read. Leaving this row unwritten until a backfill eventually reaches the
                // same file is what let a conversation known only from live ingest — the
                // normal case for a codex thread started since the last backfill — answer
                // every `LEFT JOIN` against it with NULL, which both `search()` and
                // `transcriptLocation` default to "claude": the conversation the user just
                // had resumed as the wrong agent.
                //
                // `0` binds only into the row this INSERT creates; an existing row keeps
                // whatever `readOffset(for:)` already reports, because `ON CONFLICT DO
                // UPDATE` here names every column except `offset`. Writing 0 unconditionally
                // (an `INSERT OR REPLACE`, say) would reset a backfilled file's read position
                // and send the next pass back to reading it from the top.
                //
                // The columns this DOES name are overwritten every time, on an existing row
                // as much as a new one — deliberately, not just as a side effect of reusing
                // one statement for both. This reaches every shipped agent, not only codex: a
                // session the backfill already indexed, now streaming live, has its
                // `working_directory` overwritten on every batch, because the live tab's own
                // value is a first-hand answer to "where is this conversation right now" and
                // the backfill's is not — a session moved into a worktree since the last walk
                // should read as being there, not where it used to be. The same overwrite
                // nulls `provenance` for a codex thread the backfill had recorded as `exec`:
                // once it is a live `codex resume` TUI, `exec` is no longer true, and this
                // runtime's own `ingest` call (see `CodexRuntime.attach`) never claims
                // otherwise.
                //
                // `account_home` is left NULL on a new row and untouched on an existing one: a
                // live runtime's ref carries its agent's BUILT-IN home whatever account the tab
                // runs as, so writing it would file a second account's transcript under the
                // first. `modified` is written: the file is being appended to right now, which
                // is what makes this copy the current one.
                let source_ = try prepare("""
                    INSERT INTO source(path, offset, agent, provenance, working_directory, conversation_id, modified)
                    VALUES (?, 0, ?, ?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET
                      agent = excluded.agent, provenance = excluded.provenance,
                      working_directory = excluded.working_directory,
                      conversation_id = excluded.conversation_id, modified = excluded.modified
                    """)
                defer { sqlite3_finalize(source_) }
                bind(source_, 1, ref.url.path)
                bind(source_, 2, ref.agent.rawValue)
                if let provenance = ref.provenance {
                    bind(source_, 3, provenance)
                } else {
                    sqlite3_bind_null(source_, 3)
                }
                bind(source_, 4, ref.workingDirectory)
                bind(source_, 5, ref.conversationID)
                sqlite3_bind_double(source_, 6, ref.modified.timeIntervalSince1970)
                guard sqlite3_step(source_) == SQLITE_DONE else { throw failure() }
            }

            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
        if messages.contains(where: { $0.role == .assistant }) { onReplies?() }
    }

    /// Called after a batch with at least one reply in it is stored, on the ingesting thread.
    /// `BookmarkService` reads the new rows with `replies(after:since:)`.
    var onReplies: (() -> Void)?

    /// Every agent reply stored after row `row` and said since `since`, oldest row first. Cloud
    /// sessions are left out: the files they name are not on this Mac.
    func replies(after row: Int64, since: Date) throws -> [BookmarkReply] {
        let statement = try prepare("""
            SELECT m.id, m.conversation_id, m.project_path, m.text, m.timestamp, m.source, m.offset,
                   COALESCE(s.agent, 'claude'), COALESCE(s.working_directory, ''),
                   (SELECT n.role FROM message n WHERE n.source = m.source AND n.offset > m.offset
                    ORDER BY n.offset LIMIT 1),
                   CASE WHEN s.agent IS NULL OR s.agent = 'claude' THEN NULL ELSE
                     (SELECT substr(p.text, 1, 400) FROM message p WHERE p.source = m.source AND p.offset < m.offset
                      AND p.role = 'user' ORDER BY p.offset DESC LIMIT 1) END
            FROM message m LEFT JOIN source s ON s.path = m.source
            WHERE m.id > ? AND m.role = 'assistant' AND m.timestamp >= ?
              AND m.source NOT LIKE 'cloud:%' AND COALESCE(s.provenance, '') != 'exec'
            ORDER BY m.id
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, row)
        sqlite3_bind_double(statement, 2, since.timeIntervalSince1970)
        var out: [BookmarkReply] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            out.append(BookmarkReply(
                row: sqlite3_column_int64(statement, 0), conversationID: text(statement, 1),
                projectPath: text(statement, 2), text: text(statement, 3),
                at: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                transcript: text(statement, 5), offset: Int(sqlite3_column_int64(statement, 6)),
                agent: text(statement, 7), workingDirectory: text(statement, 8),
                nextRole: optionalText(statement, 9), prompt: optionalText(statement, 10)))
        }
        return out
    }

    /// One conversation's name. `conversationNames()` reads every row, too much per bookmark.
    func conversationName(_ id: String) throws -> String? {
        let statement = try prepare("SELECT name FROM conversation WHERE conversation_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id)
        return sqlite3_step(statement) == SQLITE_ROW ? text(statement, 0) : nil
    }

    /// The newest message's row, or 0. Smaller than a remembered one after a schema rebuild.
    func lastRow() throws -> Int64 {
        let statement = try prepare("SELECT COALESCE(MAX(id), 0) FROM message")
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int64(statement, 0) : 0
    }

    func readOffset(for source: URL) -> UInt64 {
        guard let statement = try? prepare("SELECT offset FROM source WHERE path = ?") else {
            return 0
        }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, source.path)
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return UInt64(max(0, sqlite3_column_int64(statement, 0)))
    }

    // MARK: - Query

    /// The query `search` runs, for `projectCount` project placeholders. Its own member so a
    /// test can `EXPLAIN QUERY PLAN` exactly this text.
    ///
    /// `conversationCount` > 0 scopes the query to that many conversation ids, in SQL and so
    /// before LIMIT: filtering one conversation's hits out of a global top-N lets every other
    /// conversation crowd it out, which the tower's per-session search would then report as
    /// "the transcript doesn't say".
    static func searchSQL(projectCount: Int, conversationCount: Int = 0) -> String {
        let placeholders = Array(repeating: "?", count: projectCount).joined(separator: ", ")
        let conversations = conversationCount > 0
            ? "AND m.conversation_id IN (" + Array(repeating: "?", count: conversationCount).joined(separator: ", ") + ")"
            : ""
        return """
        SELECT m.id, m.conversation_id, m.project_path, m.timestamp, m.offset, m.source,
               snippet(message_fts, 0, char(2), char(3), '…', 24),
               s.agent, s.provenance, s.working_directory,
               c.repo, c.branch, c.state
        FROM message_fts
        JOIN message m ON m.id = message_fts.rowid
        -- LEFT JOIN, not JOIN: `ingest` now writes a source row's metadata in the same
        -- commit as every message row it inserts, offset-bearing or not (see its
        -- offset-less branch), so this protects only an index written before that was
        -- true — a message row that really did outlive its source row. An inner join
        -- would make such an old row's hits vanish outright instead of falling back to
        -- the NULL defaults below.
        LEFT JOIN source s ON s.path = m.source
        -- `c.id = substr(…)`, not `m.source = 'cloud:' || c.id`: only an equality on `c.id`
        -- itself is a primary-key lookup. The other spelling scans every session for every
        -- FTS match before LIMIT applies. The prefix guard keeps local rows from probing.
        LEFT JOIN cloud_session c
          ON substr(m.source, 1, 6) = 'cloud:' AND c.id = substr(m.source, 7)
        WHERE message_fts MATCH ?
          AND (substr(m.source, 1, 6) = 'cloud:' OR m.project_path IN (\(placeholders)))
          \(conversations)
          -- A stale twin answers nothing: when an older build COPIED a conversation to another
          -- account, both files are indexed, and only the newer is the conversation. Resuming
          -- the older one opened a tab on a transcript the agent no longer writes.
          AND (s.path IS NULL OR NOT EXISTS (
            SELECT 1 FROM source d
            WHERE d.conversation_id = m.conversation_id AND d.path <> m.source AND d.modified > s.modified))
        ORDER BY bm25(message_fts)
        LIMIT ?
        """
    }

    func search(_ query: String, projects: [String], limit: Int) throws -> [TranscriptHit] {
        try search(query, projects: projects, limit: limit, conversationIDs: nil)
    }

    func search(_ query: String, conversations ids: [String], projects: [String], limit: Int) throws -> [TranscriptHit] {
        // An empty list would drop the clause and search everything: the opposite of asking
        // for no conversation at all.
        guard !ids.isEmpty else { return [] }
        return try search(query, projects: projects, limit: limit, conversationIDs: ids)
    }

    /// `conversationIDs` nil searches every conversation, as every caller before the tower did.
    func search(_ query: String, projects: [String], limit: Int, conversationIDs: [String]?) throws -> [TranscriptHit] {
        // The project filter is in SQL rather than applied to the results afterwards. Doing
        // it after LIMIT would let a project that has left the sidebar consume slots in the
        // 200 and silently shrink what the user sees.
        //
        // Cloud rows bypass it: a cloud session belongs to an account, not to a sidebar
        // project, and may match no local checkout at all. The exemption is here, in the one
        // query, so the Mac panel, the phone and `flightdeck search` all see cloud hits alike.
        let ids = conversationIDs ?? []
        let statement = try prepare(Self.searchSQL(projectCount: projects.count, conversationCount: ids.count))
        defer { sqlite3_finalize(statement) }

        bind(statement, 1, query)
        for (offset, project) in projects.enumerated() {
            bind(statement, Int32(2 + offset), project)
        }
        for (offset, id) in ids.enumerated() {
            bind(statement, Int32(2 + projects.count + offset), id)
        }
        sqlite3_bind_int(statement, Int32(2 + projects.count + ids.count), Int32(limit))

        let names = try conversationNames()
        var fallbacks: [String: String?] = [:]
        func unnamed(_ conversation: String) -> String? {
            if let known = fallbacks[conversation] { return known }
            let name = firstUserMessage(inConversation: conversation).flatMap(Self.fallbackName)
            fallbacks[conversation] = .some(name)
            return name
        }
        var hits: [TranscriptHit] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let conversation = text(statement, 1)
            let source = text(statement, 5)
            let cloud = source.hasPrefix("cloud:")
            hits.append(TranscriptHit(
                rowID: sqlite3_column_int64(statement, 0),
                conversationID: conversation,
                projectPath: text(statement, 2),
                // A conversation with no name row yet (a running tab's watcher indexes its
                // messages, never its name, until the backfill reaches it) is named by what
                // the user first asked, as the backfill would; the id's leading segment only
                // when it holds no user message at all.
                conversationName: names[conversation]?.name
                    ?? unnamed(conversation)
                    ?? String(conversation.prefix(8)),
                snippet: text(statement, 6),
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                offset: Int(sqlite3_column_int64(statement, 4)),
                // Defaults to "claude" when NULL: `ingest` now writes a source row alongside
                // every message row it inserts (see the LEFT JOIN above), so NULL here means
                // only a row written before that was true, and every one of those really was
                // claude.
                agent: optionalText(statement, 7) ?? "claude",
                provenance: optionalText(statement, 8),
                workingDirectory: text(statement, 9),
                // `m.source`, not `s.path`: `s.path` comes through the LEFT JOIN and is NULL
                // whenever a hit's source row is missing (see that LEFT JOIN's own comment),
                // which would make `CodexAdapter.resumeCommand` treat the hit as having no
                // transcript and start a fresh, empty thread instead of resuming the one that
                // was searched for. `m.source` is on the inner-joined row and is never NULL.
                //
                // `""` for a cloud hit: `cloud:<id>` is not a file, and `""` is the documented
                // "unknown, do not pin" value.
                transcriptPath: cloud ? "" : source,
                origin: cloud ? .cloud : nil,
                repo: optionalText(statement, 10),
                branch: optionalText(statement, 11),
                cloudState: optionalText(statement, 12)
            ))
        }
        return hits
    }

    /// The earliest user message indexed for `id`, or nil.
    private func firstUserMessage(inConversation id: String) -> String? {
        guard let statement = try? prepare(
            "SELECT text FROM message WHERE conversation_id = ? AND role = 'user' "
            + "ORDER BY timestamp, offset LIMIT 1"
        ) else { return nil }
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return text(statement, 0)
    }

    /// A first message as a name: its first non-empty line, cut at 100 characters, the cap a
    /// sidebar title has. nil for a message with no text.
    static func fallbackName(_ message: String) -> String? {
        guard let line = message.split(whereSeparator: \.isNewline)
            .lazy.map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty })
        else { return nil }
        return line.count > 100 ? String(line.prefix(99)) + "…" : line
    }

    func conversationNames() throws -> [String: IndexedConversation] {
        let statement = try prepare(
            "SELECT conversation_id, name, project_path, agent FROM conversation"
        )
        defer { sqlite3_finalize(statement) }
        var names: [String: IndexedConversation] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            names[text(statement, 0)] = IndexedConversation(
                name: text(statement, 1), projectPath: text(statement, 2), agent: text(statement, 3)
            )
        }
        return names
    }

    func setConversationName(
        _ name: String, projectPath: String, agent: String, for id: String
    ) throws {
        let statement = try prepare(
            "INSERT INTO conversation(conversation_id, name, project_path, agent) VALUES (?, ?, ?, ?) "
            + "ON CONFLICT(conversation_id) DO UPDATE SET "
            + "name = excluded.name, project_path = excluded.project_path, agent = excluded.agent"
        )
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id)
        bind(statement, 2, name)
        bind(statement, 3, projectPath)
        bind(statement, 4, agent)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
    }

    /// The newest message, not the newest file modification: `claude --resume` appends
    /// bookkeeping records (`api-request-route`, `data-flow-records`) the moment a tab is
    /// restored, so after an app launch every open tab's transcript has the launch's mtime
    /// and ⌘K would date them all alike. Served by `message_by_conversation_time` alone —
    /// about 10ms on a 90k-message index, cheap enough for the ⌘K keystroke.
    func conversationActivity() throws -> [String: Date] {
        let statement = try prepare("""
            SELECT conversation_id, MAX(timestamp) FROM message
            WHERE timestamp > 0 GROUP BY conversation_id
            """)
        defer { sqlite3_finalize(statement) }
        var activity: [String: Date] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            activity[text(statement, 0)] = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
        }
        return activity
    }

    func messageCount(forConversation id: String) throws -> Int {
        let statement = try prepare("SELECT count(*) FROM message WHERE conversation_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(statement, 0))
    }

    func transcriptLocation(
        forConversation id: String
    ) throws -> (workingDirectory: String, transcriptPath: String, agent: String)? {
        // LEFT JOIN, not JOIN: `s.working_directory` and `s.agent` may still be missing for a
        // message written before `ingest` grew its offset-less metadata write (see `search`'s
        // own LEFT JOIN above), and an absent one means "unknown" here rather than "no such
        // conversation" — `m.source` alone is enough to answer that. `LIMIT 1` rests on how
        // the corpus walk writes rows, not on a schema constraint: every message a given
        // ingest pass files carries the source path it was read from. A conversation CAN
        // straddle two sources (a stale twin an older build copied to a second account), so
        // the current copy is asked for first, and this query answers only a conversation
        // whose source rows predate `conversation_id`.
        if let current = try currentTranscript(forConversation: id) {
            return (workingDirectory: current.workingDirectory, transcriptPath: current.path, agent: current.agent)
        }
        let statement = try prepare("""
            SELECT m.source, s.working_directory, s.agent
            FROM message m
            LEFT JOIN source s ON s.path = m.source
            WHERE m.conversation_id = ?
            LIMIT 1
            """)
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return (
            workingDirectory: text(statement, 1),
            transcriptPath: text(statement, 0),
            // Same NULL default `search` applies to this column, and for the same reason: a
            // message row can outlive its `source` row being written, and every source
            // predating this column really was claude.
            agent: optionalText(statement, 2) ?? "claude"
        )
    }

    // MARK: - Transcript moves

    func currentTranscript(forConversation id: String) throws -> IndexedTranscript? {
        let statement = try prepare("""
            SELECT path, working_directory, agent, account_home, modified FROM source
            WHERE conversation_id = ? ORDER BY modified DESC LIMIT 1
            """)
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return IndexedTranscript(
            path: text(statement, 0), workingDirectory: text(statement, 1), agent: text(statement, 2),
            accountHome: optionalText(statement, 3),
            modified: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
        )
    }

    func recordMove(_ move: TranscriptMove, files: [MovedTranscript]) throws {
        try transaction {
            try insertMove(move)
            for file in files where file.from != file.to {
                // The destination's old rows describe a file the move just replaced.
                try deleteRows(forSource: file.to)
                for sql in [
                    "UPDATE message SET source = ? WHERE source = ?",
                    "UPDATE source SET path = ?, account_home = ?, modified = ? WHERE path = ?",
                ] {
                    let statement = try prepare(sql)
                    defer { sqlite3_finalize(statement) }
                    bind(statement, 1, file.to)
                    if sql.hasPrefix("UPDATE source") {
                        bind(statement, 2, move.toHome)
                        sqlite3_bind_double(statement, 3, move.movedAt.timeIntervalSince1970)
                        bind(statement, 4, file.from)
                    } else {
                        bind(statement, 2, file.from)
                    }
                    try step(statement)
                }
            }
            // A move with no file to re-point (OpenCode's database) still changes whose home
            // the conversation is in.
            if files.isEmpty {
                let statement = try prepare("UPDATE source SET account_home = ? WHERE conversation_id = ?")
                defer { sqlite3_finalize(statement) }
                bind(statement, 1, move.toHome)
                bind(statement, 2, move.conversationID)
                try step(statement)
            }
        }
    }

    func moves(forConversation id: String) throws -> [TranscriptMove] {
        try readMoves(where: "conversation_id = ?", binding: id)
    }

    private func insertMove(_ move: TranscriptMove) throws {
        let statement = try prepare("""
            INSERT INTO transcript_move(conversation_id, agent, from_home, to_home, from_path, to_path, moved_at, reason)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }
        for (column, value) in [move.conversationID, move.agent, move.fromHome, move.toHome,
                                move.fromPath, move.toPath].enumerated() {
            bind(statement, Int32(column + 1), value)
        }
        sqlite3_bind_double(statement, 7, move.movedAt.timeIntervalSince1970)
        bind(statement, 8, move.reason)
        try step(statement)
    }

    private func readMoves(where clause: String?, binding value: String?) throws -> [TranscriptMove] {
        let statement = try prepare("""
            SELECT conversation_id, agent, from_home, to_home, from_path, to_path, moved_at, reason
            FROM transcript_move \(clause.map { "WHERE \($0)" } ?? "") ORDER BY id
            """)
        defer { sqlite3_finalize(statement) }
        if let value { bind(statement, 1, value) }
        var moves: [TranscriptMove] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            moves.append(TranscriptMove(
                conversationID: text(statement, 0), agent: text(statement, 1),
                fromHome: text(statement, 2), toHome: text(statement, 3),
                fromPath: text(statement, 4), toPath: text(statement, 5),
                movedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)),
                reason: text(statement, 7)
            ))
        }
        return moves
    }

    // MARK: - Cloud sessions

    /// What a cloud session's messages are filed under in `message.source`. The prefix is
    /// what `search` exempts from the project filter and `prune` leaves alone.
    static func cloudSource(_ id: CloudSessionID) -> String { "cloud:\(id.rawValue)" }

    func upsertCloudSessions(
        _ sessions: [CloudSessionSummary], account: String, listedAt: Date
    ) throws {
        try transaction {
            // `ON CONFLICT DO UPDATE` naming only the listing's own columns: `last_sequence`,
            // `project_path` and `text_as_of` are what the sync learned locally, and a
            // re-listing must not reset them — that would refetch every session's text on
            // every pass.
            let session = try prepare("""
                INSERT INTO cloud_session(id, agent, title, repo, branch, base_revision, state,
                                          created_at, updated_at, origin, synced_at)
                VALUES (?, 'claude', ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                  title = excluded.title, repo = excluded.repo, branch = excluded.branch,
                  base_revision = excluded.base_revision, state = excluded.state,
                  created_at = excluded.created_at, updated_at = excluded.updated_at,
                  origin = excluded.origin, synced_at = excluded.synced_at
                """)
            defer { sqlite3_finalize(session) }
            let owner = try prepare("""
                INSERT INTO cloud_session_account(cloud_id, account_id, last_listed_at)
                VALUES (?, ?, ?)
                ON CONFLICT(cloud_id, account_id) DO UPDATE SET last_listed_at = excluded.last_listed_at
                """)
            defer { sqlite3_finalize(owner) }
            // The conversation row is what names a cloud hit and what `conversationNames()`
            // matches against, so it is written with the summary rather than at first ingest.
            let conversation = try prepare("""
                INSERT INTO conversation(conversation_id, name, project_path, agent)
                VALUES (?, ?, COALESCE((SELECT project_path FROM cloud_session WHERE id = ?), ''), 'claude')
                ON CONFLICT(conversation_id) DO UPDATE SET name = excluded.name
                """)
            defer { sqlite3_finalize(conversation) }

            for summary in sessions {
                bind(session, 1, summary.id.rawValue)
                bind(session, 2, summary.title)
                bind(session, 3, summary.repo)
                bind(session, 4, summary.branch)
                bind(session, 5, summary.baseRevision)
                bind(session, 6, summary.state.rawValue)
                sqlite3_bind_double(session, 7, summary.createdAt.timeIntervalSince1970)
                sqlite3_bind_double(session, 8, summary.updatedAt.timeIntervalSince1970)
                bind(session, 9, summary.origin)
                sqlite3_bind_double(session, 10, listedAt.timeIntervalSince1970)
                try step(session)

                bind(owner, 1, summary.id.rawValue)
                bind(owner, 2, account)
                sqlite3_bind_double(owner, 3, listedAt.timeIntervalSince1970)
                try step(owner)

                bind(conversation, 1, summary.id.rawValue)
                // The name a hit is shown under: an untitled session's fallback, not "".
                bind(conversation, 2, summary.displayTitle)
                bind(conversation, 3, summary.id.rawValue)
                try step(conversation)
            }
        }
    }

    func finishCloudListing(account: String, listed: Set<CloudSessionID>) throws {
        try transaction {
            // Read-then-delete rather than `NOT IN (?, ?, …)`: a listing can run to thousands
            // of sessions, past SQLite's bound-parameter limit.
            let owned = try prepare(
                "SELECT cloud_id FROM cloud_session_account WHERE account_id = ?"
            )
            bind(owned, 1, account)
            var dropped: [String] = []
            while sqlite3_step(owned) == SQLITE_ROW {
                let id = text(owned, 0)
                if !listed.contains(CloudSessionID(rawValue: id)) { dropped.append(id) }
            }
            sqlite3_finalize(owned)

            let disown = try prepare(
                "DELETE FROM cloud_session_account WHERE cloud_id = ? AND account_id = ?"
            )
            defer { sqlite3_finalize(disown) }
            for id in dropped {
                bind(disown, 1, id)
                bind(disown, 2, account)
                try step(disown)
            }

            try deleteOwnerlessCloudSessions()
        }
    }

    func retainCloudOwners(_ accounts: Set<String>) throws {
        try transaction {
            let owners = try prepare("SELECT DISTINCT account_id FROM cloud_session_account")
            var gone: [String] = []
            while sqlite3_step(owners) == SQLITE_ROW {
                let owner = text(owners, 0)
                if !accounts.contains(owner) { gone.append(owner) }
            }
            sqlite3_finalize(owners)

            let disown = try prepare("DELETE FROM cloud_session_account WHERE account_id = ?")
            defer { sqlite3_finalize(disown) }
            for owner in gone {
                bind(disown, 1, owner)
                try step(disown)
            }

            try deleteOwnerlessCloudSessions()
        }
    }

    /// Deletes every session no account owns, with its messages, FTS rows and conversation
    /// row. Every session, not just the ones the caller disowned: a row with no owner at all
    /// (an interrupted earlier pass) is as dead as one just orphaned. Inside a transaction.
    private func deleteOwnerlessCloudSessions() throws {
        let orphans = try prepare("""
            SELECT id FROM cloud_session
            WHERE id NOT IN (SELECT cloud_id FROM cloud_session_account)
            """)
        var doomed: [String] = []
        while sqlite3_step(orphans) == SQLITE_ROW { doomed.append(text(orphans, 0)) }
        sqlite3_finalize(orphans)

        // `cloud_link` is deliberately absent: a link records a local conversation, which
        // still exists after the cloud session it came from is gone.
        for id in doomed {
            try deleteRows(forSource: Self.cloudSource(CloudSessionID(rawValue: id)))
            for sql in [
                "DELETE FROM conversation WHERE conversation_id = ?",
                "DELETE FROM cloud_session WHERE id = ?",
            ] {
                let statement = try prepare(sql)
                defer { sqlite3_finalize(statement) }
                bind(statement, 1, id)
                try step(statement)
            }
        }
    }

    func ingestCloudMessages(
        _ messages: [CloudIndexedMessage], for id: CloudSessionID, lastSequence: Int,
        textAsOf: Date
    ) throws {
        let source = Self.cloudSource(id)
        try transaction {
            // No session row means `finishCloudListing` deleted it while this fetch was in
            // flight. Text stored now would be unreachable by every delete path — `prune`
            // skips `cloud:` sources and `finishCloudListing` walks `cloud_session` — and
            // would answer every search forever, so it is dropped, not stored.
            let known = try prepare("SELECT 1 FROM cloud_session WHERE id = ?")
            defer { sqlite3_finalize(known) }
            bind(known, 1, id.rawValue)
            guard sqlite3_step(known) == SQLITE_ROW else { return }

            // Replace-by-sequence first: `message_identity` is (source, timestamp, text), so a
            // message whose text was revised under the same sequence would otherwise land
            // beside its old self rather than replacing it. FTS before `message`, for the
            // reason `deleteRows` gives.
            let unFTS = try prepare("""
                DELETE FROM message_fts
                WHERE rowid IN (SELECT id FROM message WHERE source = ? AND offset = ?)
                """)
            defer { sqlite3_finalize(unFTS) }
            let unMessage = try prepare("DELETE FROM message WHERE source = ? AND offset = ?")
            defer { sqlite3_finalize(unMessage) }
            let insert = try prepare("""
                INSERT OR IGNORE INTO message(conversation_id, project_path, role, kind, timestamp, text, source, offset)
                VALUES (?, COALESCE((SELECT project_path FROM cloud_session WHERE id = ?), ''), ?, 'text', ?, ?, ?, ?)
                """)
            defer { sqlite3_finalize(insert) }
            let intoFTS = try prepare("INSERT INTO message_fts(rowid, text) VALUES (?, ?)")
            defer { sqlite3_finalize(intoFTS) }

            for message in messages {
                for statement in [unFTS, unMessage] {
                    bind(statement, 1, source)
                    sqlite3_bind_int64(statement, 2, Int64(message.sequence))
                    try step(statement)
                }

                bind(insert, 1, id.rawValue)
                bind(insert, 2, id.rawValue)
                bind(insert, 3, message.role.rawValue)
                // A message with no stamp of its own takes the session time its text is as
                // of — the cloud analogue of the builder's file-mtime fallback.
                sqlite3_bind_double(
                    insert, 4, (message.timestamp ?? textAsOf).timeIntervalSince1970
                )
                bind(insert, 5, message.text)
                bind(insert, 6, source)
                sqlite3_bind_int64(insert, 7, Int64(message.sequence))
                try step(insert)
                // Mirror only a real insert — see `ingest` for why an ignored one must not be.
                if sqlite3_changes(db) > 0 {
                    sqlite3_bind_int64(intoFTS, 1, sqlite3_last_insert_rowid(db))
                    bind(intoFTS, 2, message.text)
                    try step(intoFTS)
                }
            }

            let progress = try prepare(
                "UPDATE cloud_session SET last_sequence = ?, text_as_of = ? WHERE id = ?"
            )
            defer { sqlite3_finalize(progress) }
            sqlite3_bind_int64(progress, 1, Int64(lastSequence))
            sqlite3_bind_double(progress, 2, textAsOf.timeIntervalSince1970)
            bind(progress, 3, id.rawValue)
            try step(progress)
        }
    }

    func cloudSessions() throws -> [StoredCloudSession] {
        var owners: [String: [String]] = [:]
        let ownerRows = try prepare(
            "SELECT cloud_id, account_id FROM cloud_session_account ORDER BY account_id"
        )
        while sqlite3_step(ownerRows) == SQLITE_ROW {
            owners[text(ownerRows, 0), default: []].append(text(ownerRows, 1))
        }
        sqlite3_finalize(ownerRows)

        var links: [String: [CloudLink]] = [:]
        let linkRows = try prepare("""
            SELECT cloud_id, local_conversation_id, account_id, checkout_path, worktree_path, teleported_at
            FROM cloud_link ORDER BY teleported_at
            """)
        while sqlite3_step(linkRows) == SQLITE_ROW {
            // A row whose id is not a UUID was not written by `recordCloudLink`; skipping it
            // beats failing the whole read.
            guard let local = UUID(uuidString: text(linkRows, 1)) else { continue }
            let cloudID = text(linkRows, 0)
            links[cloudID, default: []].append(CloudLink(
                cloudID: CloudSessionID(rawValue: cloudID), localConversationID: local,
                accountID: text(linkRows, 2), checkoutPath: text(linkRows, 3),
                worktreePath: text(linkRows, 4),
                teleportedAt: Date(timeIntervalSince1970: sqlite3_column_double(linkRows, 5))
            ))
        }
        sqlite3_finalize(linkRows)

        let statement = try prepare("""
            SELECT id, title, repo, branch, base_revision, state, created_at, updated_at, origin,
                   last_sequence, project_path, text_as_of
            FROM cloud_session ORDER BY updated_at DESC, id
            """)
        defer { sqlite3_finalize(statement) }
        var sessions: [StoredCloudSession] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = text(statement, 0)
            sessions.append(StoredCloudSession(
                summary: CloudSessionSummary(
                    id: CloudSessionID(rawValue: id), title: text(statement, 1),
                    repo: optionalText(statement, 2), branch: optionalText(statement, 3),
                    baseRevision: optionalText(statement, 4),
                    state: CloudSessionState(rawValue: text(statement, 5)) ?? .unknown,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 7)),
                    origin: optionalText(statement, 8)
                ),
                owners: owners[id] ?? [],
                lastSequence: sqlite3_column_type(statement, 9) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(statement, 9)),
                projectPath: optionalText(statement, 10),
                textAsOf: sqlite3_column_type(statement, 11) == SQLITE_NULL
                    ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 11)),
                links: links[id] ?? []
            ))
        }
        return sessions
    }

    func setCloudProjectPath(_ path: String?, for id: CloudSessionID) throws {
        try transaction {
            let session = try prepare("UPDATE cloud_session SET project_path = ? WHERE id = ?")
            defer { sqlite3_finalize(session) }
            bind(session, 1, path)
            bind(session, 2, id.rawValue)
            try step(session)

            // `""` rather than NULL on the rows that are not cloud-only: `message` and
            // `conversation` declare `project_path NOT NULL`, and `""` is what every reader
            // already takes as "no project".
            for (sql, key) in [
                ("UPDATE message SET project_path = ? WHERE source = ?", Self.cloudSource(id)),
                ("UPDATE conversation SET project_path = ? WHERE conversation_id = ?", id.rawValue),
            ] {
                let statement = try prepare(sql)
                defer { sqlite3_finalize(statement) }
                bind(statement, 1, path ?? "")
                bind(statement, 2, key)
                try step(statement)
            }
        }
    }

    func recordCloudLink(_ link: CloudLink) throws {
        let statement = try prepare("""
            INSERT OR REPLACE INTO cloud_link(cloud_id, local_conversation_id, account_id,
                                              checkout_path, worktree_path, teleported_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, link.cloudID.rawValue)
        bind(statement, 2, link.localConversationID.uuidString)
        bind(statement, 3, link.accountID)
        bind(statement, 4, link.checkoutPath)
        bind(statement, 5, link.worktreePath)
        sqlite3_bind_double(statement, 6, link.teleportedAt.timeIntervalSince1970)
        try step(statement)
    }

    func cloudLink(forLocalConversation id: UUID) throws -> CloudLink? {
        let statement = try prepare("""
            SELECT cloud_id, account_id, checkout_path, worktree_path, teleported_at
            FROM cloud_link WHERE local_conversation_id = ? ORDER BY teleported_at DESC LIMIT 1
            """)
        defer { sqlite3_finalize(statement) }
        bind(statement, 1, id.uuidString)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return CloudLink(
            cloudID: CloudSessionID(rawValue: text(statement, 0)), localConversationID: id,
            accountID: text(statement, 1), checkoutPath: text(statement, 2),
            worktreePath: text(statement, 3),
            teleportedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
        )
    }

    // MARK: - Prune

    func prune(keepingSources: Set<URL>, projects: Set<String>) throws {
        let statement = try prepare("SELECT DISTINCT source, project_path FROM message")
        var doomed: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let path = text(statement, 0)
            let project = text(statement, 1)
            // A cloud session's rows are scoped by its account's listing, not by the
            // sidebar or the transcript walk, so only `finishCloudListing` removes them.
            if path.hasPrefix("cloud:") { continue }
            if !keepingSources.contains(URL(fileURLWithPath: path)) || !projects.contains(project) {
                doomed.insert(path)
            }
        }
        sqlite3_finalize(statement)

        // Also sweep `source` rows whose file is gone but which contributed no messages —
        // an empty or all-tool transcript. Left behind, they would make the builder skip a
        // file it has never actually indexed if the path were ever reused.
        let orphans = try prepare("SELECT path FROM source")
        while sqlite3_step(orphans) == SQLITE_ROW {
            let path = text(orphans, 0)
            if !keepingSources.contains(URL(fileURLWithPath: path)) { doomed.insert(path) }
        }
        sqlite3_finalize(orphans)

        guard !doomed.isEmpty else { return }
        transactionLock.lock()
        defer { transactionLock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            for path in doomed { try deleteRows(forSource: path) }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    /// Deletes a source's messages, its FTS rows, and its read position.
    ///
    /// The FTS rows go first and by rowid: `message_fts` is external-content, so deleting
    /// from `message` alone leaves the index pointing at rows that no longer exist and
    /// `snippet()` starts returning empty strings for surviving matches.
    ///
    /// `source` is the raw `message.source` value: a transcript's path, or `cloud:<id>`.
    private func deleteRows(forSource source: String) throws {
        let statement = try prepare("""
            DELETE FROM message_fts
            WHERE rowid IN (SELECT id FROM message WHERE source = ?)
            """)
        bind(statement, 1, source)
        guard sqlite3_step(statement) == SQLITE_DONE else { sqlite3_finalize(statement); throw failure() }
        sqlite3_finalize(statement)

        for sql in ["DELETE FROM message WHERE source = ?", "DELETE FROM source WHERE path = ?"] {
            let statement = try prepare(sql)
            bind(statement, 1, source)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                sqlite3_finalize(statement); throw failure()
            }
            sqlite3_finalize(statement)
        }
    }

    // MARK: - Connection

    private func open(_ url: URL) throws {
        guard sqlite3_open_v2(
            url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil
        ) == SQLITE_OK else { throw failure() }
        // WAL so a backfill writing on a background task cannot block the overlay's read.
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=NORMAL")
    }

    private func close() {
        // `_v2`: a plain `sqlite3_close` fails outright on SQLITE_BUSY (an outstanding
        // finalized-but-not-yet-reclaimed statement), which would leak the handle here and
        // leave the file locked while `init` goes on to delete and reopen it. `_v2` instead
        // defers the actual close until every statement finalizes, and always succeeds from
        // the caller's point of view — so `db` is always safe to nil out immediately after.
        if db != nil { sqlite3_close_v2(db); db = nil }
    }

    private func isCurrentSchema() throws -> Bool {
        guard let statement = try? prepare("SELECT value FROM meta WHERE key = 'schema_version'")
        else { return false }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return false }
        return Int(text(statement, 0)) == Self.schemaVersion
    }

    private func createSchema() throws {
        try exec("""
            CREATE TABLE message(
              id INTEGER PRIMARY KEY,
              conversation_id TEXT NOT NULL,
              project_path TEXT NOT NULL,
              role TEXT NOT NULL,
              kind TEXT NOT NULL,
              timestamp REAL NOT NULL,
              text TEXT NOT NULL,
              source TEXT NOT NULL,
              offset INTEGER NOT NULL
            );
            -- (source, offset) rather than (source) alone: a cloud session re-ingests by
            -- (source, sequence-as-offset), and without the second column each replace scans
            -- the session's rows, quadratic over one ingest. Its leading column still serves
            -- every by-source lookup.
            CREATE INDEX message_by_source ON message(source, offset);
            CREATE INDEX message_by_conversation ON message(conversation_id);
            -- Makes double-ingest a no-op rather than a duplicate row: backfill and live
            -- ingest can both cover the same appended bytes (see the `ingest` doc comment),
            -- and this is what makes that overlap harmless instead of double-counting every
            -- message in it.
            CREATE UNIQUE INDEX message_identity ON message(source, timestamp, text);
            CREATE VIRTUAL TABLE message_fts USING fts5(
              text, content='message', content_rowid='id', tokenize='unicode61'
            );
            -- agent/provenance/working_directory live HERE rather than on `message`: a
            -- transcript file has exactly one of each, so this is where they normalise.
            -- Repeating them per message would cost three columns across hundreds of
            -- thousands of rows to answer a question that is per-file.
            --
            -- `conversation_id` and `modified` pick the current copy of a conversation that is
            -- on disk twice; `account_home` says whose home a file is in (NULL until the
            -- backfill's walk has seen it — see `ingest`).
            CREATE TABLE source(
              path TEXT PRIMARY KEY,
              offset INTEGER NOT NULL,
              agent TEXT NOT NULL,
              provenance TEXT,
              working_directory TEXT NOT NULL,
              conversation_id TEXT,
              account_home TEXT,
              modified REAL NOT NULL DEFAULT 0
            );
            CREATE INDEX source_by_conversation ON source(conversation_id, modified);
            -- Every move of a conversation between account homes. Not derivable from disk, so
            -- `init` carries these rows across a schema rebuild.
            CREATE TABLE transcript_move(
              id INTEGER PRIMARY KEY,
              conversation_id TEXT NOT NULL,
              agent TEXT NOT NULL,
              from_home TEXT NOT NULL,
              to_home TEXT NOT NULL,
              from_path TEXT NOT NULL,
              to_path TEXT NOT NULL,
              moved_at REAL NOT NULL,
              reason TEXT NOT NULL
            );
            CREATE INDEX transcript_move_by_conversation ON transcript_move(conversation_id);
            CREATE TABLE conversation(
              conversation_id TEXT PRIMARY KEY, name TEXT NOT NULL,
              project_path TEXT NOT NULL, agent TEXT NOT NULL
            );
            -- Claude Code Web sessions. Their text goes into `message` under source
            -- `cloud:<id>`; these tables hold what a transcript file would otherwise imply.
            -- `last_sequence`, `project_path` and `text_as_of` are learned locally by the
            -- sync and survive a re-listing.
            CREATE TABLE cloud_session(
              id TEXT PRIMARY KEY,
              agent TEXT NOT NULL,
              title TEXT NOT NULL,
              repo TEXT,
              branch TEXT,
              base_revision TEXT,
              state TEXT NOT NULL,
              created_at REAL NOT NULL,
              updated_at REAL NOT NULL,
              origin TEXT,
              last_sequence INTEGER,
              project_path TEXT,
              text_as_of REAL,
              synced_at REAL NOT NULL
            );
            -- Which accounts list a session. Two logins can see the same one, so a session
            -- row is deleted only when no account lists it any more.
            CREATE TABLE cloud_session_account(
              cloud_id TEXT NOT NULL,
              account_id TEXT NOT NULL,
              last_listed_at REAL NOT NULL,
              PRIMARY KEY(cloud_id, account_id)
            );
            -- One row per teleport. Not a foreign key to `cloud_session`: a link records a
            -- local conversation, and outlives the cloud session it came from.
            CREATE TABLE cloud_link(
              cloud_id TEXT NOT NULL,
              local_conversation_id TEXT NOT NULL,
              account_id TEXT NOT NULL,
              checkout_path TEXT NOT NULL,
              worktree_path TEXT NOT NULL,
              teleported_at REAL NOT NULL,
              PRIMARY KEY(cloud_id, local_conversation_id)
            );
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta(key, value) VALUES ('schema_version', '\(Self.schemaVersion)');
            """)
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        return statement
    }

    private func bind(_ statement: OpaquePointer?, _ column: Int32, _ value: String) {
        sqlite3_bind_text(statement, column, value, -1, Self.transient)
    }

    /// Binds NULL for nil, unlike `bind(_:_:_:)`'s callers that must never pass one.
    private func bind(_ statement: OpaquePointer?, _ column: Int32, _ value: String?) {
        if let value { bind(statement, column, value) } else { sqlite3_bind_null(statement, column) }
    }

    /// Runs a write statement to completion and resets it for its next bindings.
    private func step(_ statement: OpaquePointer?) throws {
        defer { sqlite3_reset(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
    }

    /// `body` inside `BEGIN IMMEDIATE … COMMIT`, under `transactionLock`, rolled back on throw.
    private func transaction(_ body: () throws -> Void) throws {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func text(_ statement: OpaquePointer?, _ column: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: cString)
    }

    /// Distinguishes NULL from an empty string, unlike `text(_:_:)` — needed for
    /// `provenance`, where "no provenance recorded" and "recorded as empty" are different
    /// facts, and for `agent`, whose NULL/non-NULL split decides whether the "claude" default
    /// applies.
    private func optionalText(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard let cString = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: cString)
    }

    private func failure() -> Failure {
        Failure(message: String(cString: sqlite3_errmsg(db)))
    }
}
