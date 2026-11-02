# Cloud sessions in Cmd-K — design

Date: 2026-11-02 · Status: draft for review

## Intent

Claude Code Web sessions (started on claude.ai/code or the iOS app) can be pulled to this Mac with
`claude --teleport <id>`. Today Flight Deck cannot see them. The maintainer wants them in Cmd-K beside local
conversations, searchable by their text, and openable with Return, on the Mac and on the phone.

The point is one search box for every conversation the maintainer has had, wherever it ran. Typing must stay as
fast as it is now: **no keystroke may wait on, or cause, a network request.** Cloud sessions are
fetched ahead of time, stored compactly in the existing search index, and queried locally.

## Goals

1. Every cloud session of every Claude account Flight Deck knows appears in Cmd-K (Mac and phone),
   matched by title and by message text, with archived sessions ranked below live ones.
2. Search and result display read only local storage. Network work happens in a background sync.
3. Return on a cloud result opens a tab that teleports the session into a **new git worktree** of a
   local checkout of the session's repo, under the account that owns the session.
4. The capability sits behind an **optional agent-adapter capability**, implemented for Claude only.
   Other agents return `nil`.
5. After a teleported session gets a local transcript, Cmd-K shows that conversation once, not twice.

## Non-goals

- Starting, continuing, archiving or replying to cloud sessions from Flight Deck. Read and teleport only.
- Live streaming of a running cloud session's events. A periodic sync is enough.
- Any agent other than Claude.
- A settings UI beyond what is needed to see sync state and failures.

## Anti-goals (failure even if it works)

- Typing in Cmd-K stalls, flickers or reorders because a fetch landed. Sync results arrive between
  queries, never during one.
- Flight Deck refreshes or rewrites a Claude OAuth token. Refresh tokens rotate; using one would sign
  the CLI out of that account. Flight Deck reads the stored access token and nothing else.
- A teleport changes the branch or files of the user's main checkout.
- The cloud session is modified as a side effect (opening must not send it a message).

## Facts established by live testing (2026-11-02, CLI 2.1.316)

- **List:** `GET https://api.anthropic.com/v1/code/sessions?limit=N` with
  `Authorization: Bearer <access token>`, `anthropic-version: 2023-06-01`. Paged by `cursor` (see "List paging" below).
  The older `GET /v1/sessions` (+ `anthropic-beta: ccr-byoc-2025-07-29`) also answers; not used.
- **Token:** macOS keychain generic password, service `Claude Code-credentials` for the built-in
  `~/.claude` home, otherwise `Claude Code-credentials-<first 8 hex of sha256(config dir path)>`.
  JSON field `claudeAiOauth.{accessToken, expiresAt (ms), refreshToken, subscriptionType}`.
  `claude auth status` does **not** refresh an expired token.
- **Session fields seen:** `id` (`cse_…`), `title`, `created_at`, `updated_at`, `last_event_at`,
  `status` (`active`), `status_bucket` (`completed`), `worker_status`, `connection_status`,
  `config.sources[{type: git_repository, url, revision}]`,
  `config.outcomes[{git_info{repo "Owner/name", branches[]}}]`, `config.origin` (`ios`),
  `config.model`, `user_message_count`, `unread`, `tags`. There is no `session_status` field; the CLI
  derives state from `status`/`worker_status`/`connection_status`. Archived sessions: see the
  "Archived" bullet below.
- **Events:** `GET /v1/code/sessions/{id}/events?limit=500` returned all 318 events of a 2-hour session
  (1.2 MB) newest-first, paged by `resume_cursor`. Each event: `event_id`, `event_type`,
  `sequence_num`, `created_at`, `payload` (stream-json shape: `user`, `assistant`, `system`, `result`,
  control and log events). User/assistant payloads match local transcript rows closely enough for the
  existing `TranscriptExtractor` text rules.
- **Teleport:** in a clean checkout of the repo it validates, fetches logs, checks out the session's
  branch, loads the history and stops at an empty prompt. It writes **no** local transcript until the
  first input is appended; then it writes the whole history under a **new local session UUID** with
  no field pointing back to the cloud id and no title row. The cloud session is not changed.
- **Side effect to avoid:** a bash-mode `!` line in the teleported session also started a model turn.
- **Pinning the local id works:** `claude --teleport <id> --session-id <uuid>` runs the live process
  under that UUID, and the transcript, once written, is `<uuid>.jsonl`.
- **Materialising without a model turn:** typing `/rename <title>` after the teleport writes the whole
  transcript (≈1.1 MB for the test session) plus the title, with no model call. Passing
  `--name <title>` on the command line does **not** write it.
- **Teleport into a worktree while the branch is checked out elsewhere** (main checkout on the
  session's branch, new worktree detached at `origin/master`): teleport does not fail. It loads the
  full history and reports "Session resumed without branch: Failed to checkout branch …"; the
  worktree stays detached and the main checkout is untouched.
- **Events paging (spike, 2026-11-02):** the page cursor query parameter is `cursor`. The response is
  `{data, next_cursor, resume_cursor}`; `next_cursor == resume_cursor ==` the **lowest** `sequence_num`
  on the page, and `next_cursor` is `null` on the last page (there `resume_cursor` is `1`). Pages are
  newest-first and do not overlap: `cursor=N` returns events with `sequence_num < N`. 318 events with
  `limit=50` came back as 7 pages (50x6 + 18), unique, contiguous 318..1. `limit` is honoured up to at
  least 1000 (`limit=500` returned all 318); the default is 50. `sequence_num` is a **string** in JSON.
  `resume_cursor` and `next_cursor` as *query* parameters are ignored (they return page 1 again).
- **No incremental filter on events:** `after`, `after_sequence`, `afterSequence`, `since`, `after_seq`,
  `min_sequence_num`, `sequence_num_gt`, `after_sequence_num`, `last_sequence_num`,
  `from_sequence_num`, `after_event_id`, `order`, `direction`, `sort`, `order_by` are all ignored (full
  result, 318 events, newest-first). The server does not narrow by sequence.
  **Sync strategy:** keep `last_sequence` per session; fetch newest-first with `limit=500`; follow
  `next_cursor` via `cursor=` and stop at the first event with `Int(sequence_num) <= last_sequence`
  (drop that event and the rest of the page). Typical top-up is one request.
- **List paging (correction):** the list response is `{data, next_cursor, resume_token}`. The page
  parameter is `cursor` (value = `next_cursor`); `resume_token` is **not** a page cursor — passing it
  as `resume_token`, `page_token`, `after`, etc. returns page 1 again (looping on it never ends).
  `next_cursor` is `null` when done. With `limit=5` a 24-session account walked in 5 pages, 24 unique, the
  same set as `limit=100` (one page). `limit=200` is accepted. Order is `last_event_at` descending.
  Further keys seen on a session: `environment_id`, `environment_kind`, `external_metadata`,
  `participants`, `relations`.
- **Archived:** archived sessions appear in the **default** list, with `status == "archived"`
  (`status_bucket` stays `completed`; `worker_status` e.g. `idle`/`requires_action`,
  `connection_status` `disconnected`/`connected`). Seen on the radify (19 of 24) and summer-friday
  (3 of 3) logins. `include_archived=true`, `status=archived`, `status_bucket=archived`,
  `archived=true` change nothing (all ignored; `status=active` also does not filter). No separate
  archived field exists; `external_metadata.archive_container_stop_pending_epoch` appeared on one.
  `/events` still serves archived sessions (913 events paged to the end on one; `user_message_count`
  was `0` on that remote-control session, so do not use it to decide whether a session has text).
  `GET /v1/code/sessions/{id}` (no suffix) answers 200 with a single `response_shape` key (not useful).
- **Token refresh (spike, inconclusive on subcommands):** the client token expired
  (`expiresAt` 1792127984549). The probe loop meant to run `claude mcp list|plugin list|doctor` was
  written in zsh with an unquoted `$c`, so the first call ran as `claude "mcp list"`, a **model
  prompt**, not the subcommand. That call refreshed the token (`expiresAt` became 1793692572666).
  After that the token was valid, so the later `plugin list` (also sent as a prompt) and `doctor`
  (real subcommand) cannot show anything. No other login was expired, so the test could not be
  repeated. Known: a model-prompt run refreshes; `claude auth status` does not (above); `doctor`
  output shows no sign-in step.

## Design

### 1. Adapter capability: `AgentCloudCatalog`

A new optional static capability on `AgentAdapter`, following the existing pattern (`searchCorpus`,
`textChannel`): `static var cloudCatalog: AgentCloudCatalog? { get }`, reached through the `AgentID`
switch extension, **no default** (each adapter states `nil` explicitly). `ClaudeAdapter` returns
`ClaudeCloudCatalog`.

```swift
protocol AgentCloudCatalog: Sendable {
    /// One page of the account's cloud sessions, newest first.
    func sessions(for account: AgentAccount, page: CloudPageToken?) async throws -> CloudSessionPage
    /// Messages of one session after `afterSequence`, oldest first, already reduced to search text.
    func messages(of id: CloudSessionID, for account: AgentAccount,
                  afterSequence: Int?) async throws -> [CloudIndexedMessage]
    /// The shell line that pulls `id` into the current directory, with the user's flags.
    func teleportCommand(_ id: CloudSessionID, localID: UUID, flags: [String]) -> String
}
```

- `CloudSessionSummary`: `id`, `title`, `repo` (`owner/name`, from `outcomes.git_info.repo`, else
  parsed from `sources[].url`), `branch` (first of `outcomes.git_info.branches`, may be nil),
  `baseRevision`, `state` (`running | idle | needsInput | completed | archived | failed | unknown`),
  `createdAt`, `updatedAt`, `origin`.
- `ClaudeCloudCatalog` depends on two injected seams so it is testable without network or keychain:
  `CloudHTTP` (modelled on `OpenCodeHTTP`) and `ClaudeCredentialReader` (keychain lookup → access token
  + expiry, read-only). Message reduction reuses `TranscriptExtractor`'s rules (user/assistant text only).
- Errors are typed: `.tokenMissing`, `.tokenExpired`, `.unauthorized`, `.http(status)`, `.decoding`.

### 2. Storage: the existing search index, schema v5

Cloud data lives in `search-index.sqlite`, so Cmd-K queries one store and the phone path sees the
same data. Bump `schemaVersion` to 5 (the file is a disposable cache; a rebuild refetches).

- New table `cloud_session(id PK, agent, title, repo, branch, base_revision, state, created_at,
  updated_at, last_sequence, project_path NULL, synced_at)`.
- New table `cloud_session_account(cloud_id, account_id, last_listed_at, PK(cloud_id, account_id))`.
  Two logins can see the same session (the built-in home and a named account signed in to the same
  identity, or a shared org). A session row is deleted only when **no** account lists it any more.
  The built-in `~/.claude` home uses the account id `builtin:claude`. *(Builder-check call.)*
- New table `cloud_link(cloud_id, local_conversation_id, account_id, worktree_path, teleported_at)`,
  one row per teleport (one-to-many). *(Builder-check call.)*
- Messages go into the existing `message` table: `conversation_id = <cloud id>`,
  `source = "cloud:<cloud id>"`, `offset = sequence_num`, so FTS, snippets and the
  `(source, timestamp, text)` uniqueness work unchanged. Messages are stored once per session, not
  per account.
- `SQLiteSearchIndex.search` returns cloud rows whatever the `projects` filter says (local rows stay
  filtered). The exemption lives **in the index query**, so the Mac panel, the phone and the
  `flightdeck search` CLI all see cloud hits through the one path.
- A `conversation` row per session: `name = title`, `agent = claude`, `project_path` = matched
  checkout or `""`.
- **Compact form:** only user/assistant text is kept (no tool calls, results, system, control or log
  events). The raw event JSON is never stored.
- `SearchIndexBuilder.build`'s prune must leave `cloud:` sources alone; cloud rows are pruned only by
  the cloud sync (a session absent from a complete listing of its account is deleted with its messages).

### 3. Background sync: `CloudSessionSync` (actor)

- Runs after the local backfill at launch, then every 5 minutes while the app runs, and is nudged
  (fire-and-forget) when Cmd-K opens if the last sync is older than 60 s. Results of a nudge appear on
  the next query or next panel open, never mid-query.
- Per Claude account in `liveAccounts` plus the built-in home (same enumeration as `ModelListTargets`):
  1. Read the token. Missing or expired → mark the account `needsSignIn` / `tokenStale`, skip, and
     retry on the next tick (a live Claude tab for that account refreshes the token as a side effect).
  2. List all pages. Upsert summaries and the `cloud_session_account` row. After a **complete**
     listing, drop this account's rows for sessions it no longer lists, then delete sessions no
     account lists. A listing that fails partway deletes nothing.
  3. Text second: for each session whose `updated_at` is newer than its stored text, newest first,
     fetch messages after `last_sequence` and ingest them in one transaction with the new
     `last_sequence`. The first sync therefore makes every title searchable within seconds, and
     the text fills in behind it. No age or count cap: only text is kept, which is a small fraction
     of the raw events. *(Builder-check call.)*
- At most 2 sessions' events in flight per account; 30 s request timeout; failures leave stored data
  as it was.
- Progress and per-account state feed the panel footer ("Cloud: synced 2 min ago" /
  "Cloud: field-team needs sign-in").

### 4. Matching a session's repo to a checkout: `CheckoutRegistry`

The maintainer's rule: look at the remotes of **every project Flight Deck has ever seen**; if none match, show a
folder picker on open.

- "Ever seen" = union of: current sidebar projects; a new persisted list of every project path ever
  added to the sidebar (recorded from now on); the working directories of transcripts found in every
  account's `projects/` directory (gives history from before this feature); folders picked in the
  folder picker (below); worktrees this feature created.
- For each existing path, read all remote URLs (`git config --get-regexp '^remote\..*\.url$'`),
  normalise to lowercase `owner/name` for github.com (ssh and https forms), and cache keyed by path +
  mtime of the git config file. Refreshed during the cloud sync, never on a keystroke.
- A session's `project_path` = the matching path in this order: sidebar project, then most recently
  used. Stored in `cloud_session.project_path` and the `conversation` row.
- Cloud results are **not** filtered to sidebar projects (local results still are). An unmatched
  session shows with its repo name in place of a project name.

### 5. Search results: one kind, a few flags

Per the maintainer, the index and results stay the same shape; cloud adds flags. Cloud rows are
`SearchResultKind.conversation(<cloud id>)`, plus optional fields on `NameCandidate`, `SearchResult`,
`TranscriptHit` and `WireConversation`:

- `origin: .local | .cloud` (absent = local), `repo`, `branch`, `cloudState`, `accountID`.
- Wire fields are added with hand-written `decodeIfPresent`, as `TranscriptHit` does today, so old
  phones and Macs keep decoding.
- Recency = `updated_at` (cloud rows have a real time, unlike local name candidates' `.distantPast`).
- Ranking: within each tier, archived cloud rows sort after all others; otherwise unchanged.
- Row: a cloud badge on the agent glyph, `repo · branch` where the project name goes when unmatched,
  state shown only when `running` or `needsInput`.

### 6. Opening a cloud result

New activation case `SearchActivation.Activation.teleport(cloudID:, accountID:, repo:, branch:,
checkout: String?)`, planned when the result's `origin == .cloud`:

1. **Already open** — a live tab whose `cloudSessionID` is this id → select it.
2. **Already local** — the newest `cloud_link` for this id has a transcript on disk, and the cloud
   `updated_at` is not newer than that teleport → plan the normal `.resume` of that local
   conversation. If the cloud is newer, teleport again (steps 3–6) into a new worktree with a new
   UUID; the older local conversation stays as an ordinary local row. *(Builder-check call.)*
3. **No checkout matched** — show an `NSOpenPanel` on the Mac. If the chosen folder's remotes do not
   include the repo, warn and allow anyway. Record the folder in the registry.
4. **Worktree** — never the main checkout. From the matched checkout, `git fetch <remote that
   matched>` (fetch only touches refs, never the working tree), then create
   `<checkout>/.claude/worktrees/teleport-<short id>[-n]`:
   - session branch exists on the remote and is not checked out anywhere →
     `git worktree add -b <branch> <path> <remote>/<branch>` (teleport then finds it already checked out);
   - branch exists but is checked out in another worktree (including the main checkout) →
     `git worktree add -b teleport/<short id> <path> <remote>/<branch>`; the code is right even
     though teleport reports it could not check out the session branch (observed; harmless);
   - no branch (session pushed nothing) → `git worktree add --detach <path> <remote>/<default branch>`.
   *(Builder-check call, based on the worktree test above.)*
5. **Tab** — a new `Session` in that worktree, bound to the **session's owning account** (not the
   account resolver's pick). Flight Deck mints a UUID, records it as `local_conversation_id` before
   launch, and runs `cloudCatalog.teleportCommand(id, localID:, flags:)` →
   `claude --teleport <cloud id> --session-id <uuid> <flags>`. The tab's `pinnedConversationID` is that
   UUID and `cloudSessionID` is the cloud id. The project row for the tab is the matched checkout's
   project (added to the sidebar if absent, as `addProjectThenResume` does today).
6. **Materialise at once** — when the teleported session reaches its prompt, Flight Deck sends
   `/rename <title>` through the existing text channel. That writes the transcript and its title with
   no model turn, so the conversation is resumable locally (`claude --resume <uuid>`) and the normal
   transcript watcher indexes it.
   - **Restore before the transcript exists** (relaunch or reopen from closed history between launch
     and the `/rename`): the tab persists `cloudSessionID` and its worktree. On restore, if
     `<uuid>.jsonl` is absent, it runs the teleport again with the same UUID in the same worktree
     instead of `claude --resume`. *(Builder-check call.)*
7. **One row afterwards** — once the linked local transcript exists, the local conversation row hides
   the cloud row unless the cloud session's `updated_at` is newer than the teleport (then both show,
   the cloud one labelled "newer in cloud").

`SessionStore.openConversation` and `FleetService.openConversation` gain the non-UUID cloud path
instead of rejecting it.

### 7. Phone

The phone gets cloud rows through the same catalogue and hits frames, with the new optional fields,
and renders the cloud badge. `search.open` with a cloud id runs the Mac flow above. If step 3 (folder
picker) is needed, the Mac shows the picker and the phone gets a `needs_mac` reply shown as
"Choose a folder on the Mac".

### 8. `flightdeck` CLI

`flightdeck search` and `flightdeck open` use the same `search.query` / `search.open` requests as the
phone, so they follow the Mac paths above. Changes:

- `search` plain output marks cloud hits and prints `repo · branch` in place of the project name;
  `--json` carries the new fields as they are.
- `open` accepts a cloud id; `--project` becomes optional for cloud ids. Given, it is the checkout to
  make the worktree from. Absent, the registry match is used; with no match the command fails with
  `no checkout of <owner/name> found; pass --project PATH` (no folder picker from the CLI).
- Help text updated for both.

## Left to the builder

- Exact file layout, type names beyond those above, SQL details, and UI pixel work.
- Whether the remote-URL cache is a table in the search DB or a small JSON file.

## Open items to settle by spike before building

1. ~~Pinning the local id up front~~ — settled: `--session-id` works (see Facts).
2. ~~Teleport into a worktree~~ — settled for the "branch checked out elsewhere" case (see Facts);
   confirm the plain case (branch already checked out in the new worktree) during the live test.
3. ~~Token refresh without Flight Deck touching the token~~ — settled: no non-model command is known
   to refresh. Only a model-prompt run was seen to (see Facts); `claude auth status` does not, and
   `doctor` was not tested on an expired token. The plan stands: wait for a live tab to refresh it, and
   show `needsSignIn` in the footer.
4. ~~Archived sessions~~ — settled: `status == "archived"` in the default list; no filter parameter;
   `/events` still serves them. Map to `.archived`.
5. ~~Events paging~~ — settled: `cursor=` pages newest-first, no overlap, no sequence filter. Sync
   fetches newest-first and stops at the first `sequence_num <= last_sequence` (see Facts). The list
   pages with `cursor=<next_cursor>`, not `resume_token`.

## Testing

- Unit: `ClaudeCloudCatalog` decoding and paging against synthetic fixtures shaped like the observed
  responses (never commit real responses; they hold private conversation text); keychain service-name
  derivation; event reduction; `CheckoutRegistry` remote normalisation and match order; schema v5 and
  prune rules; ranking with archived rows; activation planning for all six cases; wire round trips with
  and without the new fields.
- Integration: sync against a fake `CloudHTTP` proving keystroke queries never call it.
- Live: `flightdeck search "field-level encryption"` returns the field-team cloud session, then
  `flightdeck open cse_01AdxweMSeSKXFzYANNbbX9N` opens a tab that teleports it into a new worktree of
  `~/Projects/Startups/beacon/beacon`, writes `<uuid>.jsonl` via `/rename`, sends no message, and
  leaves the main checkout's branch and files unchanged.

## After it ships (the maintainer's instruction)

Commit the work, swap in a Release build (built in the main checkout from master), and notify the
"Envestnet 11-02" Flight Deck session that it is in.
