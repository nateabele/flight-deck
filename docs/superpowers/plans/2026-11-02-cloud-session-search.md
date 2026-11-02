# Cloud Sessions in Cmd-K Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Claude Code Web sessions of every known Claude account are pre-indexed into the local search index, appear in Cmd-K / phone / `flightdeck search`, and open with Return by teleporting into a new git worktree.

**Architecture:** A new optional adapter capability `AgentCloudCatalog` (Claude only) fetches session lists and event text over HTTP with the account's keychain access token (read-only). A background actor `CloudSessionSync` writes compact user/assistant text into new tables of `search-index.sqlite` (schema v5); every search path reads only SQLite. A new activation case creates a worktree, launches `claude --teleport <id> --session-id <uuid>`, and types `/rename <title>` to write the local transcript without a model turn.

**Tech Stack:** Swift 6, AppKit/SwiftUI, SQLite FTS5 (existing `SQLiteSearchIndex`), Security.framework (keychain), URLSession, XCTest, xcodegen + xcodebuild.

**Spec:** `docs/superpowers/specs/2026-11-02-cloud-session-search-design.md`

**Execution:** subagent-driven, on branch `feat/cloud-sessions` in an agent worktree (copy `scripts/local.env` and `build/hostd-release/` in). Tasks 1–3, 4 and 5 are independent once Task 0 lands; 6 needs 3+4+5; 7 needs 4; 8 needs 7; 9 needs 5; 10 needs 8+9; 11 needs 10; 12 needs 11.

## Global Constraints

- No keystroke in Cmd-K, phone search or `flightdeck search` may wait on or cause a network request.
- Flight Deck never refreshes, writes or deletes a Claude OAuth token; it reads `claudeAiOauth.accessToken` / `expiresAt` only.
- Keychain service: `Claude Code-credentials` for the built-in `~/.claude` home; otherwise `Claude Code-credentials-<first 8 lowercase hex of sha256(utf8 config-dir path, no trailing slash)>`.
- List endpoint: `GET https://api.anthropic.com/v1/code/sessions?limit=100[&resume_token=…]`; events: `GET /v1/code/sessions/{id}/events?limit=500[&resume_cursor=…]`. Headers: `Authorization: Bearer <token>`, `anthropic-version: 2023-06-01`, `Content-Type: application/json`. Request timeout 30 s.
- Only user/assistant text is stored (`TranscriptExtractor` rules). Raw event JSON is never persisted. Test fixtures are synthetic — never commit real API responses.
- A teleport never runs in, checks out in, or edits the main checkout. Opening never sends the cloud session a message; the only text typed is `/rename <title>`.
- Built-in home account id: `builtin:claude`. Search source key for cloud messages: `cloud:<cloud id>`. Worktree path: `<checkout>/.claude/worktrees/teleport-<short id>[-n]`, short id = last 8 chars of the cloud id, lowercased.
- Sync cadence: after launch backfill, every 300 s, plus a nudge on Cmd-K open when last sync > 60 s. ≤ 2 sessions' events in flight per account.
- New wire fields are optional and decoded with hand-written `decodeIfPresent`; absent `origin` means local.
- Build/test: `./scripts/test-logic.sh` (FleetKit/IntakeKit), `FD_TEST_LOCAL=1 FD_TEST_FILTER=… ./scripts/test-unit.sh` (FlightDeck), `./scripts/build-ios.sh && ./scripts/test-ios.sh` (FleetKit/Mobile). Full gate `./scripts/test-unit.sh` before merge.
- Worktree hygiene (from past incidents): copy `scripts/local.env` and `build/hostd-release/` into any agent worktree; `git rebase master`, rebuild and retest before `merge --ff-only`; rebase again right before merging.

## Review Focus

1. **Token expires mid-sync** (401 on page 2 of a listing) → that account's listing counts as incomplete: nothing is deleted, state becomes `tokenStale`. Test in Task 6.
2. **Two accounts list the same session, one then stops** → session stays; only when both stop listing it is it deleted. Test in Task 4.
3. **Cloud session with no repo source** (started without a repo) → indexed and searchable; Return refuses with a clear message ("This cloud session has no repository to teleport into") rather than opening a picker. Test in Task 8.
4. **Main checkout dirty or on the session branch** → worktree still created from the remote ref; main checkout's HEAD and status unchanged. Test in Task 9.
5. **Relaunch between teleport launch and `/rename`** → restore re-runs the teleport with the same UUID in the same worktree, not `claude --resume`. Test in Task 10.

---

### Task 0: Close the remaining spikes

**Files:**
- Modify: `docs/superpowers/specs/2026-11-02-cloud-session-search-design.md` (Facts + "Spikes" sections)

Read-only probes against the API with the field-team login (`CLAUDE_CONFIG_DIR=~/.claude-field-team`, keychain `Claude Code-credentials-05ba3f0c`). Never print tokens; never commit responses.

- [ ] **Step 1:** Events paging — request `/events?limit=50` for `cse_01AdxweMSeSKXFzYANNbbX9N`, follow `resume_cursor`, record order, whether pages overlap, and whether any of `after`, `after_sequence`, `since` query params narrow the result (compare counts). Record the incremental strategy the sync will use (`afterSequence` filter if one exists; otherwise page newest-first and stop at the first `sequence_num <= last_sequence`).
- [ ] **Step 2:** Archived — list with `?include_archived=true` and `?status=archived` on each logged-in account; record any archived session's distinguishing field/value, and whether `/events` serves it. If none exist, record that and map `status == "archived"` or `status_bucket == "archived"` to `.archived`.
- [ ] **Step 3:** Token refresh — check whether `claude mcp list`, `claude plugin list` or `claude doctor` under an expired-token login (`~/.claude-client`, keychain `…-e8d2908b`) changes `expiresAt` without a model call. Record the result; if none does, the spec's "wait for a live tab" rule stands and no task changes.
- [ ] **Step 4:** Update the spec's Facts and Spikes sections with the findings. Commit: `docs: cloud session spikes — events paging, archived, token refresh`.

---

### Task 1: `AgentCloudCatalog` capability and cloud model types

**Files:**
- Create: `Sources/FlightDeck/Agents/Cloud/AgentCloudCatalog.swift`
- Modify: `Sources/FlightDeck/Agents/AgentAdapter.swift` (protocol member + `AgentID` switch beside `searchCorpus` ~:864)
- Modify: every adapter: `ClaudeAdapter.swift` (temporarily `nil` until Task 3), `Codex/CodexAdapter.swift`, `Grok/…`, `Gemini/…`, `OpenCode/…` → `static let cloudCatalog: AgentCloudCatalog? = nil`
- Test: `Tests/FlightDeckTests/AgentCloudCatalogTests.swift`

**Interfaces:**
- Produces:
  - `struct CloudSessionID: Hashable, Codable, Sendable, RawRepresentable { let rawValue: String }` with `var shortID: String` (last 8 chars, lowercased).
  - `enum CloudSessionState: String, Codable, Sendable { case running, idle, needsInput, completed, archived, failed, unknown }`
  - `struct CloudSessionSummary: Equatable, Sendable { id: CloudSessionID; title: String; repo: String? /* "owner/name", lowercased */; branch: String?; baseRevision: String?; state: CloudSessionState; createdAt: Date; updatedAt: Date; origin: String? }`
  - `struct CloudSessionPage: Equatable, Sendable { sessions: [CloudSessionSummary]; next: CloudPageToken? }`, `struct CloudPageToken: Equatable, Sendable { let rawValue: String }`
  - `struct CloudIndexedMessage: Equatable, Sendable { sequence: Int; role: IndexedMessage.Role; text: String; timestamp: Date? }`
  - `enum CloudCatalogError: Error, Equatable { case tokenMissing, tokenExpired, unauthorized, http(Int), decoding(String) }`
  - `protocol AgentCloudCatalog: Sendable` — `sessions(for: AgentAccount, page: CloudPageToken?) async throws -> CloudSessionPage`; `messages(of: CloudSessionID, for: AgentAccount, afterSequence: Int?) async throws -> [CloudIndexedMessage]` (oldest first); `teleportCommand(_: CloudSessionID, localID: UUID, flags: [String]) -> String`.
  - `AgentAdapter.cloudCatalog: AgentCloudCatalog? { get }` (static, no default) and `nonisolated var AgentID.cloudCatalog: AgentCloudCatalog?`.

- [ ] **Step 1: Write the failing tests:** `testNonClaudeAgentsRefuseCloudCatalog`: `XCTAssertNil` of `cloudCatalog` for `.codex`, `.grok`, `.gemini`, `.opencode`; `testShortIDIsLastEightLowercased`: `CloudSessionID(rawValue: "cse_01AdxweMSeSKXFzYANNbbX9N").shortID == "annbbx9n"`.
- [ ] **Step 2:** Run `FD_TEST_LOCAL=1 FD_TEST_FILTER=AgentCloudCatalogTests ./scripts/test-unit.sh` → fails to compile.
- [ ] **Step 3:** Add the types, protocol member with a doc comment in the style of `searchCorpus` ("no default: `nil` is a real answer"), the `AgentID` switch, and `nil` conformances.
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(cloud): AgentCloudCatalog capability and cloud session types`.

---

### Task 2: Keychain credential reader and HTTP seam

**Files:**
- Create: `Sources/FlightDeck/Agents/Cloud/ClaudeCredentialReader.swift`
- Create: `Sources/FlightDeck/Agents/Cloud/CloudHTTP.swift`
- Test: `Tests/FlightDeckTests/ClaudeCredentialReaderTests.swift`

**Interfaces:**
- Produces:
  - `struct ClaudeAccessToken: Equatable, Sendable { let value: String; let expiresAt: Date? }` (`description` must not print `value`).
  - `protocol ClaudeCredentialReading: Sendable { func token(forConfigHome home: URL, isBuiltIn: Bool) throws -> ClaudeAccessToken? }`
  - `struct KeychainClaudeCredentialReader: ClaudeCredentialReading` using `SecItemCopyMatching` (`kSecClassGenericPassword`, `kSecAttrService`, `kSecReturnData`), read-only.
  - `static func ClaudeCredentialReader.serviceName(forConfigHome: URL, isBuiltIn: Bool) -> String`
  - `static func ClaudeCredentialReader.parse(_ data: Data) throws -> ClaudeAccessToken?` (JSON `claudeAiOauth.accessToken`, `expiresAt` ms).
  - `protocol CloudHTTP: Sendable { func get(_ url: URL, headers: [String: String]) async throws -> (Data, Int) }` and `struct URLSessionCloudHTTP: CloudHTTP` (ephemeral session, 30 s timeout), modelled on `OpenCodeHTTP` in `Agents/OpenCode/OpenCodeClient.swift:265-304`.

- [ ] **Step 1: Failing tests:**
  - `testServiceNameBuiltIn`: `serviceName(forConfigHome: ~/.claude, isBuiltIn: true) == "Claude Code-credentials"`.
  - `testServiceNameHashesConfigDir`: for `URL(fileURLWithPath: "/Users/me/.claude-field-team")` → `"Claude Code-credentials-05ba3f0c"`; for `/Users/me/.claude-robot-summer-camp` → `"…-c1172b99"` (values measured live).
  - `testParseReadsTokenAndExpiry`: synthetic JSON `{"claudeAiOauth":{"accessToken":"tok","expiresAt":1793659298000,"refreshToken":"r"}}` → value `"tok"`, `expiresAt == Date(timeIntervalSince1970: 1793659298)`.
  - `testParseMissingOAuthReturnsNil`: `{}` → `nil`.
  - `testTokenDescriptionHidesValue`: `String(describing: token)` does not contain `"tok"`.
- [ ] **Step 2:** Run filter `ClaudeCredentialReaderTests` → FAIL.
- [ ] **Step 3:** Implement (CryptoKit `SHA256`).
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(cloud): read-only Claude keychain token reader and HTTP seam`.

---

### Task 3: `ClaudeCloudCatalog`

**Files:**
- Create: `Sources/FlightDeck/Agents/Cloud/ClaudeCloudCatalog.swift`
- Modify: `Sources/FlightDeck/Agents/ClaudeAdapter.swift` → `static let cloudCatalog: AgentCloudCatalog? = ClaudeCloudCatalog()`
- Test: `Tests/FlightDeckTests/ClaudeCloudCatalogTests.swift`, fixtures `Tests/FlightDeckTests/Fixtures/cloud/{sessions-page1.json,sessions-page2.json,events-page1.json,events-page2.json}` (synthetic, shaped like the spec's Facts)

**Interfaces:**
- Consumes: Task 1 types; Task 2 `ClaudeCredentialReading`, `CloudHTTP`.
- Produces: `struct ClaudeCloudCatalog: AgentCloudCatalog { init(http: CloudHTTP = URLSessionCloudHTTP(), credentials: ClaudeCredentialReading = KeychainClaudeCredentialReader(), now: @Sendable () -> Date = Date.init) }`; `static func ClaudeCloudCatalog.repo(fromSourceURL: String) -> String?`.

Rules: `repo` = `config.outcomes[].git_info.repo` lowercased, else parsed from `config.sources[type=git_repository].url`; `branch` = first of `outcomes[].git_info.branches`; `baseRevision` = `sources[].revision`. State: archived per Task 0 finding; `worker_status == "running"` → `.running`; `"requires_action"` → `.needsInput`; `status_bucket == "completed"` → `.completed`; `"failed"` → `.failed`; `worker_status == "idle"` → `.idle`; else `.unknown`. Token nil → `.tokenMissing`; `expiresAt < now` → `.tokenExpired` (no request made); HTTP 401/403 → `.unauthorized`. Messages: reduce `payload` of `event_type` `user`/`assistant` with the same text rules as `TranscriptExtractor` (reuse its row-to-text function; extract a shared helper if it is private), apply the Task 0 incremental strategy, return oldest first. `teleportCommand` → `claude --teleport <id> --session-id <uuid-lowercased> <ClaudeFlagSerializer-quoted flags>\n`.

- [ ] **Step 1: Failing tests:**
  - `testDecodesSummaryFields` (repo `"orchard/beacon"`, branch `"scratch/field-encryption-spike"`, state `.completed`, dates).
  - `testFollowsResumeTokenAcrossPages` (fake HTTP returns page1 with `resume_token`, page2 without; second call URL contains `resume_token=`).
  - `testRepoFromSourceURLWhenNoOutcome` (`https://github.com/Orchard/beacon` → `"orchard/beacon"`; `git@github.com:Orchard/beacon.git` → same).
  - `testExpiredTokenThrowsWithoutRequest` (fake HTTP records zero calls).
  - `test401MapsToUnauthorized`.
  - `testMessagesKeepUserAssistantTextOnlyOldestFirst` (fixture mixes `system`, `control_request`, `tool_result`; output roles/sequence ascending; texts exact).
  - `testMessagesAfterSequenceSkipsOlder`.
  - `testTeleportCommand`: `== "claude --teleport cse_X --session-id 0e79fc8c-1abb-4136-8325-ff2504466546\n"` with no flags.
  - `testClaudeAdapterExposesCatalog`: `XCTAssertNotNil(AgentID.claude.cloudCatalog)`.
- [ ] **Step 2:** Run filter `ClaudeCloudCatalogTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(cloud): ClaudeCloudCatalog over the code sessions API`.

---

### Task 4: Search index schema v5 — cloud tables, ownership, links, search exemption

**Files:**
- Modify: `Sources/FlightDeck/Search/SQLiteSearchIndex.swift` (`schemaVersion` 4→5 at :27; schema ~:450-487; `search` ~:227; prune)
- Modify: `Sources/FlightDeck/Search/SearchIndex.swift` (protocol additions)
- Modify: `Sources/FlightDeck/Search/SearchIndexBuilder.swift` (prune passes cloud sources through)
- Modify: `Sources/FleetKit/Search/SearchResult.swift` (`TranscriptHit` gains optional `origin`, `repo`, `branch`, `cloudState` — FleetKit, `decodeIfPresent`)
- Test: `Tests/FlightDeckTests/SQLiteSearchIndexCloudTests.swift`, `Tests/FleetKitTests/TranscriptHitCloudWireTests.swift`

**Interfaces:**
- Produces on `SearchIndex`:
  - `func upsertCloudSessions(_ s: [CloudSessionSummary], account: String, listedAt: Date) throws`
  - `func finishCloudListing(account: String, listed: Set<CloudSessionID>) throws` (drops this account's other ownership rows, then deletes sessions with no owner, their messages and conversation rows)
  - `func ingestCloudMessages(_ m: [CloudIndexedMessage], for id: CloudSessionID, lastSequence: Int) throws` (one transaction; `source = "cloud:<id>"`, `offset = sequence`)
  - `func cloudSessions() throws -> [StoredCloudSession]` where `struct StoredCloudSession: Equatable, Sendable { summary: CloudSessionSummary; owners: [String]; lastSequence: Int?; projectPath: String?; links: [CloudLink] }`
  - `func setCloudProjectPath(_ path: String?, for id: CloudSessionID) throws`
  - `func recordCloudLink(_ link: CloudLink) throws`, `struct CloudLink: Equatable, Sendable { cloudID: CloudSessionID; localConversationID: UUID; accountID: String; worktreePath: String; teleportedAt: Date }`
  - `search(_:projects:limit:)` unchanged signature; cloud rows (`source LIKE 'cloud:%'`) bypass the `project_path IN (…)` filter and come back with `origin = "cloud"`, `repo`, `branch`, `cloudState` populated.
  - `conversationNames()` includes cloud sessions (name = title, projectPath = matched path or `""`).
- FleetKit `TranscriptHit`: `public let origin: String?`, `repo: String?`, `branch: String?`, `cloudState: String?`.

- [ ] **Step 1: Failing tests:**
  - `testSchemaV5RebuildsV4File` (open a v4 file → tables `cloud_session`, `cloud_session_account`, `cloud_link` exist).
  - `testCloudHitsIgnoreProjectFilter` (local message in `/a`, cloud message with project `""`; `search(…, projects: ["/b"])` returns only the cloud hit with `origin == "cloud"`, `repo == "orchard/beacon"`).
  - `testSharedSessionSurvivesOneOwnerDropping` (accounts A and B list X; `finishCloudListing(account: "A", listed: [])` → X remains; then B → X, its messages and conversation row are gone).
  - `testIngestIsIdempotentPerSequence` (ingest seq 1–3 twice → 3 messages; `lastSequence == 3`).
  - `testBuilderPruneKeepsCloudSources` (`SearchIndexBuilder.build(refs: [])` leaves cloud messages).
  - `testLinksAreOneToMany`.
  - FleetKit `testTranscriptHitDecodesWithoutCloudFields` (old JSON → `origin == nil`) and `testTranscriptHitRoundTripsCloudFields`.
- [ ] **Step 2:** Run `./scripts/test-logic.sh` and filter `SQLiteSearchIndexCloudTests,SearchIndexBuilderTests` → FAIL.
- [ ] **Step 3:** Implement. Existing `SQLiteSearchIndexTests` must still pass unchanged.
- [ ] **Step 4:** Rerun both → PASS.
- [ ] **Step 5:** Commit `feat(search): schema v5 with cloud sessions, ownership and links`.

---

### Task 5: `CheckoutRegistry` — every project ever seen, matched by remote

**Files:**
- Create: `Sources/FlightDeck/Cloud/CheckoutRegistry.swift`
- Create: `Sources/FlightDeck/Cloud/KnownProjects.swift` (persisted JSON `known-projects.json` beside the session snapshot in `FileSessionPersistence.defaultDirectory`)
- Modify: `Sources/FlightDeck/SessionStore.swift` `addProject(at:selecting:)` (:4610) → `KnownProjects.record(path)`
- Test: `Tests/FlightDeckTests/CheckoutRegistryTests.swift`

**Interfaces:**
- Produces:
  - `static func CheckoutRegistry.normalizedRepo(fromRemoteURL: String) -> String?` (github.com ssh/https/`.git` → lowercase `owner/name`; non-GitHub → nil)
  - `actor CheckoutRegistry { init(known: KnownProjects, git: GitRemoteReading = ShellGitRemoteReader(), transcriptCWDs: @Sendable () -> [String]); func refresh() async; func checkout(forRepo: String, sidebar: [String]) -> String? }` — order: a sidebar path that matches; else the most recently used matching path (KnownProjects `lastUsed`).
  - `protocol GitRemoteReading: Sendable { func remoteURLs(at path: String) -> [String] }` (runs `git -C <path> config --get-regexp ^remote\..*\.url$`; cached by path + mtime of `<git dir>/config`)
  - `final class KnownProjects: @unchecked Sendable { func record(_ path: String, at: Date); func remember(_ path: String) /* folder picker */; var all: [(path: String, lastUsed: Date)] }`
  - Transcript CWDs: reuse each account's `projects/` scan already done by `ClaudeSearchCorpus` (`TranscriptRef.workingDirectory`), passed in by AppDelegate.

- [ ] **Step 1: Failing tests:** `testNormalizesSSHAndHTTPS` (`git@github.com:Orchard/beacon.git`, `https://github.com/Orchard/Beacon`, `ssh://git@github.com/orchard/beacon` → `"orchard/beacon"`; `https://gitlab.com/x/y` → nil); `testMatchesAnyRemoteNotJustOrigin` (path with remotes `me=nateabele/beacon`, `origin=Orchard/beacon`); `testSidebarBeatsRecency`; `testMissingPathsAreSkipped`; `testRecordPersistsAcrossInstances`.
- [ ] **Step 2:** Run filter `CheckoutRegistryTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(cloud): CheckoutRegistry matches repos to any checkout Flight Deck has seen`.

---

### Task 6: `CloudSessionSync` and app wiring

**Files:**
- Create: `Sources/FlightDeck/Cloud/CloudSessionSync.swift`
- Modify: `Sources/FlightDeck/AppDelegate.swift` (`startSearch` :364-427: start sync after backfill; `presentSearch` :431: nudge)
- Modify: `Sources/FlightDeck/Search/SearchModel.swift` + `SearchOverlayView.swift` footer (cloud status line)
- Test: `Tests/FlightDeckTests/CloudSessionSyncTests.swift`

**Interfaces:**
- Consumes: `AgentID.claude.cloudCatalog`, Task 4 index API, Task 5 `CheckoutRegistry`.
- Produces:
  - `struct CloudSyncAccount: Sendable { id: String /* AgentAccount.id.uuidString or "builtin:claude" */; displayName: String; account: AgentAccount }`
  - `enum CloudAccountState: Equatable, Sendable { case ok(Date), needsSignIn, tokenStale, failed(String) }`
  - `actor CloudSessionSync { init(catalog: AgentCloudCatalog, index: SearchIndex, registry: CheckoutRegistry, accounts: @Sendable () async -> [CloudSyncAccount], sidebar: @Sendable () async -> [String], now: @Sendable () -> Date = Date.init); func syncOnce() async; func start(interval: Duration = .seconds(300)); func nudge(ifOlderThan: Duration = .seconds(60)); var states: [String: CloudAccountState] { get }; var lastSync: Date? { get } }`
  - Accounts: Claude accounts from `preferences.liveAccounts` + built-in home, the same enumeration as `ModelListTargets` (`Intake/ModelListRefresher.swift:8-42`).

`syncOnce`: per account — list all pages → `upsertCloudSessions`; only if every page succeeded → `finishCloudListing`; then `registry.refresh()` and `setCloudProjectPath` for each session; then text for sessions whose `updatedAt` > stored text time, newest first, ≤ 2 concurrent, `ingestCloudMessages`. Error mapping → `states`.

- [ ] **Step 1: Failing tests** (fake catalog, in-memory index):
  - `testTitlesLandBeforeText` (after listing, `conversationNames()` has the title before any `messages` call completes — gate the fake).
  - `testPartialListingDeletesNothing` (page 2 throws `.unauthorized` → previously stored session still present; state `.tokenStale`… map `.unauthorized` → `.tokenStale`, `.tokenMissing` → `.needsSignIn`).
  - `testUnchangedSessionsAreNotRefetched` (second `syncOnce` with same `updatedAt` → zero `messages` calls).
  - `testAtMostTwoEventFetchesInFlight`.
  - `testSearchNeverCallsCatalog` (run `index.search` / `SearchModel` query path while sync is idle; fake catalog call count unchanged).
  - `testProjectPathAssignedFromRegistry`.
- [ ] **Step 2:** Run filter `CloudSessionSyncTests` → FAIL.
- [ ] **Step 3:** Implement; wire in AppDelegate (start after the backfill task completes; nudge in `presentSearch`); footer text `"Cloud: synced <relative>"` or `"Cloud: <displayName> needs sign-in"` (first failing account).
- [ ] **Step 4:** Rerun plus `SearchBackfillWiringTests,SearchModelTests` → PASS.
- [ ] **Step 5:** Commit `feat(cloud): background sync of cloud sessions into the search index`.

---

### Task 7: Results, ranking and rows (Mac + phone + catalogue)

**Files:**
- Modify (FleetKit): `Sources/FleetKit/Search/SearchResult.swift` (`NameCandidate`, `SearchResult` gain `origin`, `repo`, `branch`, `cloudState`, `accountID` optional/defaulted), `Sources/FleetKit/Search/SearchRanker.swift` (archived-last tie rule), `Sources/FleetKit/WireSearch.swift` (`WireConversation` gains `origin`, `repo`, `branch`, `cloudState`, `updatedAt`)
- Modify: `Sources/FlightDeck/Search/SearchCandidates.swift` (cloud candidates not project-filtered; recency = `updatedAt`; hide cloud row when newest link's transcript exists and cloud not newer; else label "newer in cloud")
- Modify: `Sources/FlightDeck/Search/SearchOverlayView.swift` (`SearchResultRow` :100 — cloud badge, `repo · branch` when unmatched, state for running/needsInput)
- Modify: `Sources/FlightDeck/Fleet/FleetService.swift` `conversationCatalogue()` (:308) include cloud entries regardless of open projects
- Modify (Mobile): `Sources/FlightDeckMobile/PhoneSearchCandidates.swift`, `SessionSearchResults.swift` (badge + repo label)
- Test: `Tests/FleetKitTests/SearchRankerTests.swift`, `Tests/FleetKitTests/WireConversationWireTests.swift`, `Tests/FlightDeckTests/SearchCandidatesTests.swift`, `Tests/FlightDeckMobileTests/PhoneSearchCandidatesTests.swift`

**Interfaces:**
- Consumes: Task 4 `StoredCloudSession`, `TranscriptHit` cloud fields.
- Produces: `public enum ConversationOrigin: String, Codable, Sendable { case local, cloud }`; fields `origin: ConversationOrigin?` (nil = local), `repo: String?`, `branch: String?`, `cloudState: String?`, `accountID: String?` on `NameCandidate` and `SearchResult`; `SearchCandidates.build(…, cloud: [StoredCloudSession], transcriptExists: (UUID) -> Bool)`.

- [ ] **Step 1: Failing tests:** `testArchivedCloudSortsLastWithinTier`; `testCloudCandidateNotFilteredBySidebar`; `testLinkedLocalHidesCloudRow`; `testCloudNewerShowsBoth`; `testWireConversationDecodesOldJSON` / `…RoundTripsCloudFields`; phone `testCloudConversationShowsRepoWhenNoProject`.
- [ ] **Step 2:** Run `./scripts/test-logic.sh`, filter `SearchCandidatesTests`, `./scripts/test-ios.sh` → FAIL.
- [ ] **Step 3:** Implement. Exhaustive switches on the phone stay compiling (no new `SearchResultKind` case).
- [ ] **Step 4:** Rerun all three → PASS; `./scripts/build-ios.sh` succeeds.
- [ ] **Step 5:** Commit `feat(search): cloud sessions in results, ranking, rows and phone catalogue`.

---

### Task 8: Activation planning for cloud results (pure)

**Files:**
- Modify: `Sources/FlightDeck/Search/SearchActivation.swift`
- Test: `Tests/FlightDeckTests/SearchActivationTests.swift`

**Interfaces:**
- Consumes: Task 7 `SearchResult` cloud fields; Task 4 `CloudLink`.
- Produces:
  - `case teleport(TeleportPlan)` and `case refuse(String)` added to `Activation`
  - `struct TeleportPlan: Equatable { cloudID: CloudSessionID; accountID: String; title: String; repo: String; branch: String?; checkout: String? /* nil → folder picker */ }`
  - `ActiveSession` gains `cloudSessionID: CloudSessionID?`
  - `static func plan(for:openSessions:projects:cloud: CloudActivationFacts?) -> Activation` where `struct CloudActivationFacts: Equatable { links: [CloudLink]; updatedAt: Date; transcriptExists: (UUID) -> Bool }` (closure excluded from Equatable)

Order: open tab with this `cloudSessionID` → `.select`; newest link with transcript and `updatedAt <= teleportedAt` → `.resume` of that UUID (projectPath = link's worktree's checkout project); `repo == nil` → `.refuse("This cloud session has no repository to teleport into")`; else `.teleport` with `checkout` = result's `projectPath` if non-empty else nil.

- [ ] **Step 1: Failing tests:** `testCloudOpenTabSelects`, `testCloudLinkedAndCurrentResumesLocal`, `testCloudNewerThanLinkTeleportsAgain`, `testCloudWithoutRepoRefuses`, `testCloudUnmatchedPlansPicker` (`checkout == nil`), `testLocalPlansUnchanged` (existing cases still pass).
- [ ] **Step 2:** Run filter `SearchActivationTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(search): plan teleport activations for cloud results`.

---

### Task 9: Teleport worktree creation

**Files:**
- Create: `Sources/FlightDeck/Cloud/TeleportWorktree.swift`
- Test: `Tests/FlightDeckTests/TeleportWorktreeTests.swift` (real `git` in a temp dir: bare "remote" + clone)

**Interfaces:**
- Produces: `struct TeleportWorktree { static func prepare(checkout: String, repo: String, branch: String?, shortID: String, git: GitRunning = ShellGit()) throws -> String /* worktree path */ }`; `protocol GitRunning { func run(_ args: [String], in dir: String) throws -> String }`; `enum TeleportWorktreeError: Error, Equatable { case noMatchingRemote(String), gitFailed(String) }`.

Steps inside `prepare`: pick the remote whose URL normalises to `repo` (Task 5 `normalizedRepo`), `git fetch <remote>`; path `<checkout>/.claude/worktrees/teleport-<shortID>`, suffix `-2`, `-3`… if taken; branch on remote and not checked out in any worktree (`git worktree list --porcelain`) → `worktree add -b <branch> <path> <remote>/<branch>`; checked out elsewhere → `-b teleport/<shortID>[-n]`; no branch or not on remote → `--detach <path> <remote>/HEAD`. Never runs `checkout`, `reset`, `stash` or `pull` in `checkout`.

- [ ] **Step 1: Failing tests:** `testCreatesBranchWorktreeWhenFree`; `testUsesTeleportBranchWhenMainHasSessionBranch` (main checkout on the branch and dirty → main `HEAD`, branch and `git status --porcelain` identical before/after); `testDetachedWhenNoBranch`; `testSuffixesWhenPathTaken`; `testPicksMatchingRemoteNotOrigin`; `testNoMatchingRemoteThrows`.
- [ ] **Step 2:** Run filter `TeleportWorktreeTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(cloud): create teleport worktrees without touching the main checkout`.

---

### Task 10: Launching the teleport tab, materialising, restoring

**Files:**
- Modify: `Sources/FlightDeck/SessionModel.swift` (`Session.cloudSessionID: CloudSessionID?`)
- Modify: `Sources/FlightDeck/SessionPersistence.swift` (`SessionSnapshot.Entry.cloudSessionID: String?`, optional for old snapshots)
- Modify: `Sources/FlightDeck/SessionStore.swift` (`openConversation` :6630 handles `.teleport` / `.refuse`; new `openTeleport`; restore path; `resumeExisting` :6510)
- Modify: `Sources/FlightDeck/ClaudeSession.swift` (teleport launch line via `ClaudeCloudCatalog.teleportCommand`)
- Modify: `Sources/FlightDeck/AppDelegate.swift` (Return → `.teleport` with `checkout == nil` shows `NSOpenPanel`, warns if the folder's remotes lack the repo, `KnownProjects.remember`)
- Test: `Tests/FlightDeckTests/TeleportLaunchTests.swift`

**Interfaces:**
- Consumes: Task 8 `TeleportPlan`; Task 9 `TeleportWorktree.prepare`; Task 4 `recordCloudLink`; Task 5 `KnownProjects`.
- Produces: `func SessionStore.openTeleport(_ plan: TeleportPlan, checkout: String, selecting: Bool) -> Result<UUID, TeleportFailure>`; `enum TeleportFailure: Error, Equatable { case accountUnavailable, worktree(String), launch }`.

Flow: resolve the `AgentAccount` whose id string == `plan.accountID` (or the built-in home) — **not** `AccountResolver`; `TeleportWorktree.prepare`; mint `localID`; `recordCloudLink` **before** launch; add project for `checkout` if absent (`addProject(at:selecting:false)`); new `Session(workingDirectory: worktree, pinnedConversationID: localID, agent: .claude, accountID:, cloudSessionID: plan.cloudID)`; initial input = `teleportCommand(cloudID, localID:, flags:)`; then `submitCommand("/rename \(sanitizedTitle)", to: tab)` — it queues until the agent is idle (`flushPromptQueue`), so it lands after the teleport finishes. Restore: if `cloudSessionID != nil` and `<transcriptDirectory>/<localID>.jsonl` is missing → initial input is the teleport command again (same UUID, same worktree) and the `/rename` is queued again; otherwise the normal `resumeCommand`.

- [ ] **Step 1: Failing tests:** `testTeleportUsesOwningAccountNotResolver`; `testLinkRecordedBeforeLaunch`; `testInitialInputIsTeleportWithPinnedID`; `testRenameQueuedAfterLaunch` (the queued prompt is exactly `/rename Field-level encryption options`); `testRestoreWithoutTranscriptReteleports`; `testRestoreWithTranscriptResumes`; `testSnapshotDecodesWithoutCloudField`; `testRefusePlanShowsMessageAndOpensNothing`.
- [ ] **Step 2:** Run filter `TeleportLaunchTests,SessionPersistenceTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun plus `SearchActivationEnrichmentTests` → PASS.
- [ ] **Step 5:** Commit `feat(cloud): open cloud results as teleport tabs in a worktree`.

---

### Task 11: Phone and fleet open path

**Files:**
- Modify: `Sources/FlightDeck/Fleet/FleetService.swift` (`openConversation` :378 — non-UUID ids look up the cloud session instead of returning `.unknownConversation`; new failure `needsMac`)
- Modify: `Sources/FleetKit/TimelineFrames.swift` (`search.open` `projectPath` may be empty for cloud ids; no frame shape change)
- Modify (Mobile): open-result handling shows "Choose a folder on the Mac" for `needs_mac`
- Test: `Tests/FlightDeckTests/FleetConnectorSearchTests.swift`, `Tests/FlightDeckMobileTests/SessionSearchModelTests.swift`

**Interfaces:**
- Consumes: Task 8 planning, Task 10 `openTeleport`.
- Produces: error code `"needs_mac"` (Mac shows the folder picker itself when the request came from the phone and `checkout == nil`); `"no_repository"` for `.refuse`.

- [ ] **Step 1: Failing tests:** `testOpenCloudIDTeleports`; `testOpenUnknownCloudIDIsUnknownConversation`; `testOpenCloudUnmatchedRepliesNeedsMac`; `testOpenCloudWithoutRepoRepliesNoRepository`; phone `testNeedsMacShowsChooseFolderMessage`.
- [ ] **Step 2:** Run filters + `./scripts/test-ios.sh` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(fleet): open cloud sessions from the phone`.

---

### Task 12: `flightdeck` CLI

**Files:**
- Modify: `Sources/FlightDeckCLI/CLIArguments.swift` (:49 `open(conversation:projectPath:)` → `projectPath: String?`; parse :340-349)
- Modify: `Sources/FlightDeckCLI/CLIRunner.swift` (:304, :683 plain-text output) and `CLIOutput.swift`
- Modify: `Sources/FlightDeckCLI/CLIHelp.swift` (:226-240)
- Modify: `Sources/FlightDeck/Fleet/FleetService.swift` — for a cloud id with a non-empty `projectPath`, use it as the checkout; empty + no registry match → `needs_checkout` error
- Test: `Tests/FlightDeckTests/CLIArgumentsTests.swift` (or the existing CLI test file), `CLIOutputTests`

**Interfaces:**
- Consumes: Task 4 `TranscriptHit` cloud fields; Task 11 error codes.
- Produces: plain output line for a cloud hit `☁ <title>  <repo · branch>  <id>`; `open` errors: `needs_checkout` → `no checkout of <owner/name> found; pass --project PATH`; `no_repository` → `this cloud session has no repository to teleport into`.

- [ ] **Step 1: Failing tests:** `testOpenAcceptsCloudIDWithoutProject` (`["open","cse_X"]` → `.open(conversation:"cse_X", projectPath:nil)`); `testOpenLocalUUIDStillRequiresProject`; `testSearchPrintsCloudMarkerAndRepo`; `testNeedsCheckoutMessage`.
- [ ] **Step 2:** Run filter → FAIL.
- [ ] **Step 3:** Implement; update help text for `search` and `open`.
- [ ] **Step 4:** Rerun → PASS.
- [ ] **Step 5:** Commit `feat(cli): search and open cloud sessions`.

---

### Task 13: Full gates and live check

- [ ] **Step 1:** In the feature worktree: `git rebase master`; `./scripts/test-logic.sh`; `./scripts/test-unit.sh` (remote gate); `./scripts/build-ios.sh && ./scripts/test-ios.sh`. All pass; fix regressions in the owning task's files.
- [ ] **Step 2:** Merge: rebase on master again, `git checkout master && git merge --ff-only <branch>` (commits already made per task; spec and plan docs included).
- [ ] **Step 3:** Release build in the main checkout per `docs/AGENT-OPERATIONS.md` §2 (`./scripts/build-hostd-linux.sh` first if `build/hostd-release/` is stale; `xcodebuild … -configuration Release -derivedDataPath DerivedData build`), then `FD_SWAP_CHECK_ONLY=1 ./scripts/swap-release.sh`, then the detached swap.
- [ ] **Step 4:** Live check on the swapped app:
  - wait for the footer to show `Cloud: synced …`;
  - `flightdeck search "field-level encryption"` lists `cse_01AdxweMSeSKXFzYANNbbX9N` with `orchard/beacon · scratch/field-encryption-spike`;
  - `flightdeck open cse_01AdxweMSeSKXFzYANNbbX9N` opens a tab in `~/Projects/Startups/beacon/beacon/.claude/worktrees/teleport-annbbx9n`;
  - within 60 s `~/.claude-field-team/projects/<encoded worktree path>/<uuid>.jsonl` exists, the tab title is "Field-level encryption options", no model turn ran, and the cloud session's `updated_at` is unchanged (`/v1/code/sessions` probe);
  - `git -C ~/Projects/Startups/beacon/beacon status -sb` and `rev-parse HEAD` match their pre-test values;
  - Cmd-K for "encryption" shows one row for it (local), not two.
  - Close the tab; leave the worktree (the maintainer can delete it).
- [ ] **Step 5:** Notify the "Envestnet 11-02" Flight Deck session with `flightdeck peer` (find it with `flightdeck ls`): one short message that cloud sessions are now in Cmd-K / `flightdeck search` and open by teleport into a worktree, with the build's commit hash.
