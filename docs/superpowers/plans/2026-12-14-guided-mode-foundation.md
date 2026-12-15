# Guided mode foundation (Plan 1 of 6) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A project can be put in guided mode. Its tabs then load the guide pack, whatever agent they
run. After the direction brief is confirmed, a guided tab cannot end a turn on a question, an offer, or
a step handed back, and cannot sit on a permission dialog. Flight Deck enforces this itself on every
agent, and through native hooks where the agent has them.

**Architecture:**
- **`Packages/GuideKit`** is a Foundation-and-CryptoKit SwiftPM package that holds every pure rule:
  the brief state, the decision log, the turn judge, the hook codecs and gates, the command policy
  and the `fd-guide` argument parser.
- **`fd-guide`** is a thin tool target over GuideKit, embedded at `Contents/MacOS/fd-guide`.
- **`Resources/GuidePlugin/`** is the guide pack.
- **The app** gains the preference, the first-run sheet, delivery to each agent, permission profiles,
  and `GuideGate`, which watches turn ends and open prompts on guided tabs.

**Tech Stack:** Swift 5 mode for the app (`SWIFT_VERSION: "5.0"`, do not change), Swift 6 tools for
GuideKit, XcodeGen, XCTest, zsh for one wrapper script.

**Spec:** `docs/superpowers/specs/2026-12-14-guided-builders-design.md` (approved 2026-12-14). This
plan covers spec §1, §2a (the `brief`, `decide`, `gate` and `hook` tools), §5 and §6 (questions and
permission dialogs). These are left to later plans:
- Plan 2: the vault and `flightdeck need`.
- Plan 3: catalog, bootstrap and ship for the web app stack, plus the `git` shim, `guide-setup` and
  `fd-guide doctor` (including the Homebrew routes), and the guided "New product" folder.
- Plan 4: accounts and `/chrome`.
- Plan 5: the other four stacks.
- Plan 6: the rails sweep and the full rails deny list.

## Global Constraints

- Every new field on `Preferences`/`ProjectSettings` is Optional, so older `preferences.v1` blobs
  still decode. `ProjectSettings` changes update its hand-written `CodingKeys`, `init(from:)`,
  `encode(to:)` and `isEmpty`.
- **Never** `defaults delete dev.flightdeck.FlightDeck`. Never launch a bundle from `DerivedData/`.
  Never loop `./scripts/smoke.sh` (AGENTS.md rules 1–4).
- Files written into an agent's home follow the managed-folder contract of `CodexBundledSkill`: a
  `flightdeck-` prefix, a digest sidecar, a folder the user edited or deleted left alone, and nothing
  written by a Debug build.
- **Skill names.** The spec's `guide:start` is the skill folder `guide-start` (likewise `guide-explain`).
  The claude plugin is named `fd`, so claude shows `fd:guide-start`. Every other agent sees
  `guide-start`. The frontmatter `name:` always equals the folder name.
- **A hook never fails closed on its own error.** A malformed payload, a missing `fd-guide`, or a
  missing project means allow, with exit 0 and empty stdout. Only a rule decision denies or blocks.
- **Swarm workers are guided, but not gated.** Their tabs get `FD_GUIDE_ROLE=worker`. Every other
  guided tab gets `FD_GUIDE_ROLE=guide`. Hooks and `GuideGate` apply the ask and stop gates only to
  `guide`. Workers keep the rails (`CommandPolicy`, and Plan 6) and the `BLOCKED:` route (spec §1.4).
- **Outside a guided tab nothing changes.** "Guided" means the env var `FD_GUIDED=1`, which only
  guided tabs get. Every guide hook and skill checks it first.
- **The gate is closed only when the brief state is `.confirmed`.** `absent`, `draft` and `stale` (an
  amendment awaiting confirmation) leave questions allowed. *(Planner's call, implementing spec §5
  "Changing direction".)*
- Comments explain *why* and name the failure they prevent (CONVENTIONS.md). Commits are lowercase,
  behavioral and imperative, with the trailer `Co-Authored-By: Claude Opus 5 (1M context) <noreply@anthropic.com>`.
- This checkout is shared. Run `git add` on named paths only, and never `git stash` or `git checkout .`.

## Review Focus

1. **A brief edited after confirmation.** The digest changes, the state becomes `.stale`, and questions
   are allowed again until the amendment is confirmed. An edit that only touches whitespace still
   counts as an edit. *Test: `BriefTests.testEditingAConfirmedBriefMakesItStale` (Task 1).*
2. **A follow-up loop.** Flight Deck's gate sends at most one follow-up per turn the person started. The
   turn that answers a follow-up is never gated, even if it ends on a question.
   *Test: `GuideGateTests.testTheTurnAfterAFollowUpIsNeverGated` (Task 14).*
3. **A question inside code or a quote.** A final line that ends in `?` inside a fenced code block is
   not a question to the person. *Test: `TurnJudgeTests.testAQuestionMarkInsideACodeFenceIsNotAQuestion` (Task 3).*
4. **A hook run outside Flight Deck.** A grok or agy home install runs in the user's own sessions: no
   `FD_GUIDED`, so allow, with no output. *Test: `HookRunnerTests.testOutsideAGuidedTabEveryHookAllowsSilently` (Task 4).*
5. **A permission dialog for a destructive command on an agent with no dialog-free mode.** The policy
   denies `git push --force` and tells the agent why, and allows an ordinary `npm test`.
   *Test: `GuideGateTests.testAPolicyAgentsPermissionDialogIsAnsweredByThePolicy` (Task 14).*
6. **A swarm worker in a guided project.** It ends a turn with "BLOCKED: need an API key?", and neither
   the stop hook nor `GuideGate` redirects it. *Tests: `HookRunnerTests.testAWorkerIsNeverGated`
   (Task 4) and `GuideGateTests.testASwarmWorkerIsNotGated` (Task 14).*

## File map

| Path | Responsibility |
|---|---|
| `Packages/GuideKit/Package.swift` | The package manifest. One library, `GuideKit`, and `GuideKitTests`. |
| `Packages/GuideKit/Sources/GuideKit/GuideContext.swift` | `GuideProject` (where `.guide/` is) and `GuideContext` (guided or not, from env and cwd). |
| `…/GuideKit/Brief.swift` | The brief state, the digest and the confirmation record. |
| `…/GuideKit/DecisionLog.swift` | Appending to and parsing `.guide/decisions.md`. |
| `…/GuideKit/TurnJudge.swift` | Whether a final message ends on an offer, a question, a hand-back or a click instruction. |
| `…/GuideKit/Hooks/HookCodec.swift` | The agent-neutral `HookInput`/`HookDecision`, and `ClaudeHookCodec`. |
| `…/GuideKit/Hooks/HookRunner.swift` | `AskGate`, `StopGate`, and the hook entry point (stdin to stdout). |
| `…/GuideKit/Hooks/HooksManifest.swift` | The agent-neutral manifest, and its claude `hooks.json` translation. |
| `…/GuideKit/CommandPolicy.swift` | Allow or deny for a permission request (minimal list; it grows in Plan 6). |
| `…/GuideKit/FDGuideArguments.swift` | The `fd-guide` argv parser. |
| `Sources/FDGuide/main.swift` | The `fd-guide` executable: parse, dispatch, print JSON. |
| `Resources/GuidePlugin/**` | The guide pack: plugin manifest, skills, orientation, hooks, hook wrapper. |
| `Sources/FlightDeck/Guide/GuidePluginLocation.swift` | The bundled and materialized guide pack paths. |
| `Sources/FlightDeck/Guide/GuideLaunch.swift` | The guided env vars, and per-agent option changes (plugin dir, permission profile). |
| `Sources/FlightDeck/Guide/GuideGate.swift` | Flight Deck's own gate: turn ends and open prompts on guided tabs. |
| `Sources/FlightDeck/Guide/FirstRunSheet.swift` | The "Do you write code?" sheet. |
| `Sources/FlightDeck/Guide/BriefConfirmSheet.swift` | The confirm card for agents with no plan approval. |
| `Sources/FlightDeck/Preferences/Preferences.swift`, `ProjectSettings.swift`, `PreferencesStore.swift` | `GuideMode`, `GuidePreferences`, `ProjectSettings.guided`, and accessors. |
| `Sources/FlightDeck/SessionStore.swift` | Wiring: options, launch environment, the first-run flag, and the gate hookup. |
| `Sources/FlightDeck/Agents/Codex/CodexBundledSkill.swift` | A guide-pack root for guide skills. |
| `Sources/FlightDeck/Agents/AgentOrientation.swift`, `Agents/Gemini/AgyOrientation.swift`, `Agents/Grok/GrokAdapter.swift`, `Agents/Codex/CodexAdapter.swift` | Delivery of the guide pack to each agent. |
| `Sources/FlightDeck/Delegation/RouteShims.swift`, `DelegationBootstrap.swift` | Keeping extra tool links (`fd-guide`) in the shim dir. |
| `Sources/FlightDeckCLI/*` | The `flightdeck guide confirm-brief` verb. |
| `project.yml`, `scripts/test-logic.sh`, `scripts/test-guidekit.sh` | Targets, embedding, bundling, and the test lane. |

---

### Task 1: GuideKit package, project context and brief state

**Files:**
- Create: `Packages/GuideKit/Package.swift`, `Packages/GuideKit/Sources/GuideKit/GuideContext.swift`, `Packages/GuideKit/Sources/GuideKit/Brief.swift`
- Create: `scripts/test-guidekit.sh`
- Modify: `scripts/test-logic.sh` (run GuideKit's `swift test` first; fail if it fails), `AGENTS.md` (layout row and Commands line)
- Test: `Packages/GuideKit/Tests/GuideKitTests/BriefTests.swift`, `GuideContextTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct GuideProject: Equatable, Sendable {
      public let root: URL
      public init(root: URL)
      public var guideDirectory: URL            // root/.guide
      public var briefURL: URL                  // .guide/direction.md
      public var confirmationURL: URL           // .guide/direction.confirmed.json
      public var decisionsURL: URL              // .guide/decisions.md
      /// Walks up from `start` to the nearest directory holding `.guide/`; nil if none.
      public static func locate(from start: URL) -> GuideProject?
  }
  public struct GuideContext: Equatable, Sendable {
      public let guided: Bool                   // environment["FD_GUIDED"] == "1"
      public let explainMore: Bool              // environment["FD_GUIDE_EXPLAIN"] == "more"
      public let isWorker: Bool                 // environment["FD_GUIDE_ROLE"] == "worker"
      public let project: GuideProject?
      public static func current(environment: [String: String], cwd: URL) -> GuideContext
  }
  public struct BriefConfirmation: Codable, Equatable, Sendable {
      public let digest: String; public let confirmedAt: Date; public let via: String  // "plan-approval" | "card"
  }
  public enum BriefState: Equatable, Sendable {
      case absent, draft(digest: String), confirmed(BriefConfirmation)
      case stale(BriefConfirmation, currentDigest: String)
      public var isConfirmed: Bool              // true only for .confirmed
      public var label: String                  // "absent" | "draft" | "confirmed" | "stale"
  }
  public enum Brief {
      public static func digest(of data: Data) -> String          // lowercase hex SHA-256
      public static func state(in project: GuideProject) -> BriefState
      @discardableResult
      public static func confirm(in project: GuideProject, via: String, now: Date) throws -> BriefConfirmation
  }
  public enum BriefError: Error, Equatable { case noBrief }
  ```

- [ ] **Step 1: Write the failing tests**

```swift
final class BriefTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("brief-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".guide"), withIntermediateDirectories: true)
    }
    func write(_ s: String) throws { try Data(s.utf8).write(to: GuideProject(root: root).briefURL) }

    func testNoBriefIsAbsent() { XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .absent) }
    func testAnUnconfirmedBriefIsADraft() throws {
        try write("# Direction\n")
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .draft(digest: Brief.digest(of: Data("# Direction\n".utf8))))
    }
    func testConfirmingRecordsTheDigestAndCloses() throws {
        try write("# Direction\n")
        let c = try Brief.confirm(in: GuideProject(root: root), via: "card", now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .confirmed(c))
        XCTAssertTrue(Brief.state(in: GuideProject(root: root)).isConfirmed)
        XCTAssertEqual(c.via, "card")
    }
    func testEditingAConfirmedBriefMakesItStale() throws {
        try write("# Direction\n"); let c = try Brief.confirm(in: GuideProject(root: root), via: "card", now: .now)
        try write("# Direction\n ")   // whitespace-only edit still counts
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .stale(c, currentDigest: Brief.digest(of: Data("# Direction\n ".utf8))))
        XCTAssertFalse(Brief.state(in: GuideProject(root: root)).isConfirmed)
    }
    func testConfirmingWithNoBriefThrows() {
        XCTAssertThrowsError(try Brief.confirm(in: GuideProject(root: root), via: "card", now: .now)) {
            XCTAssertEqual($0 as? BriefError, .noBrief) }
    }
    func testAnUnreadableConfirmationIsTreatedAsADraft() throws {
        try write("x"); try Data("not json".utf8).write(to: GuideProject(root: root).confirmationURL)
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)).label, "draft")
    }
}
final class GuideContextTests: XCTestCase {
    func testGuidedOnlyWithTheExactFlag() {
        XCTAssertTrue(GuideContext.current(environment: ["FD_GUIDED": "1"], cwd: URL(fileURLWithPath: "/")).guided)
        XCTAssertFalse(GuideContext.current(environment: ["FD_GUIDED": "true"], cwd: URL(fileURLWithPath: "/")).guided)
        XCTAssertFalse(GuideContext.current(environment: [:], cwd: URL(fileURLWithPath: "/")).guided)
    }
    func testLocateWalksUpToTheGuideFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("loc-\(UUID())")
        let deep = root.appendingPathComponent("src/app")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".guide"), withIntermediateDirectories: true)
        XCTAssertEqual(GuideProject.locate(from: deep)?.root.standardizedFileURL, root.standardizedFileURL)
    }
}
```

- [ ] **Step 2: Run them and confirm they fail**

Run: `swift test --package-path Packages/GuideKit`
Expected: a build failure, because `GuideProject`, `Brief` and the rest are undefined.

- [ ] **Step 3: Write the code**

- `Package.swift`: swift-tools-version 6.0, `platforms: [.macOS(.v14)]`, the library `GuideKit`, and the
  test target `GuideKitTests`. Add a header comment: "Foundation and CryptoKit only; the rules here run
  in hooks, so they must start fast and must not link the app."
- Write `GuideContext.swift` and `Brief.swift` to the interfaces above.
  - The confirmation file is JSON with ISO-8601 dates.
  - `state` reads the brief bytes. When there is no confirmation file, or it does not decode, the
    state is a draft. When the confirmation's digest matches, it is confirmed. Otherwise it is stale.
- `scripts/test-guidekit.sh`: `swift test --package-path Packages/GuideKit`, with `DEVELOPER_DIR` set
  as in the other scripts, exiting non-zero on failure.
- `scripts/test-logic.sh`: run `scripts/test-guidekit.sh` before the xcodebuild lane. Skip it when
  `FD_TEST_FILTER` is set and names no GuideKit class.
- `AGENTS.md`:
  - a Layout row: `Packages/GuideKit/`, the pure rules of guided mode, tested by
    `scripts/test-guidekit.sh` and the logic lane.
  - a Commands line for `./scripts/test-guidekit.sh`.

- [ ] **Step 4: Run them and confirm they pass**

Run: `./scripts/test-guidekit.sh`
Expected: `Executed 8 tests, with 0 failures`.

- [ ] **Step 5: Commit**

```bash
git add Packages/GuideKit scripts/test-guidekit.sh scripts/test-logic.sh AGENTS.md
git commit -m "feat(guide): a guided project's direction brief knows whether it is confirmed"
```

---

### Task 2: The decision log

**Files:**
- Create: `Packages/GuideKit/Sources/GuideKit/DecisionLog.swift`
- Test: `Packages/GuideKit/Tests/GuideKitTests/DecisionLogTests.swift`

**Interfaces:**
- Consumes: `GuideProject` (Task 1).
- Produces:
  ```swift
  public struct Decision: Equatable, Sendable {
      public var date: Date; public var what: String; public var why: String
      public var instead: String?; public var undo: String
      public init(date: Date, what: String, why: String, instead: String?, undo: String)
  }
  public enum DecisionLog {
      public static func render(_ d: Decision) -> String
      public static func append(_ d: Decision, to project: GuideProject) throws   // creates the file with "# Decisions\n\n" when absent
      public static func entries(in project: GuideProject) -> [Decision]
  }
  public enum DecisionError: Error, Equatable { case emptyField(String) }       // "what" | "why" | "undo"
  ```
- The format is fixed, because `guide-explain` and the Plan 6 sweep parse it:
  ```text
  ## 2026-12-14T10:22:00Z — Use Supabase auth
  - Why: free tier covers the first 50k users
  - Instead of: Clerk
  - To change: say "use Clerk for sign-in"
  ```
  The `Instead of` line is omitted when `instead` is nil. Each entry ends with a blank line. Newlines
  inside a field are folded to spaces, so one field never spills into the next.

- [ ] **Step 1: Write the failing tests**

```swift
func testRenderIsTheFixedFormat() {
    let d = Decision(date: Date(timeIntervalSince1970: 1_797_000_000), what: "Use Supabase auth",
                     why: "free tier", instead: "Clerk", undo: "say \"use Clerk\"")
    XCTAssertEqual(DecisionLog.render(d), """
    ## 2026-12-12T13:20:00Z — Use Supabase auth
    - Why: free tier
    - Instead of: Clerk
    - To change: say "use Clerk"

    """)
}
func testAppendThenParseRoundTripsInOrder()            // two appends -> entries == [first, second]
func testAFieldWithANewlineCannotForgeAnEntry() {      // why: "a\n## 2020 — fake" -> entries.count == 1
}
func testAnEmptyWhatIsRefused() {                      // throws DecisionError.emptyField("what"), file unchanged
}
```

- [ ] **Step 2: Run them and confirm they fail**: `./scripts/test-guidekit.sh`. Expected: a build failure.
- [ ] **Step 3: Write `DecisionLog.swift` to the interface.** Dates use `ISO8601DateFormatter` in UTC with
  no fractional seconds.
- [ ] **Step 4: Run them and confirm they pass**: `./scripts/test-guidekit.sh`. Expected: all pass.
- [ ] **Step 5: Commit**: `git add Packages/GuideKit && git commit -m "feat(guide): decisions an agent makes instead of asking are logged in a fixed format"`

---

### Task 3: The turn judge

**Files:**
- Create: `Packages/GuideKit/Sources/GuideKit/TurnJudge.swift`
- Test: `Packages/GuideKit/Tests/GuideKitTests/TurnJudgeTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct TurnVerdict: Equatable, Sendable {
      public enum Rule: String, Sendable { case clickInstruction, handback, offer, question }
      public let rule: Rule
      public let reason: String          // what to tell the agent; constants below
  }
  public enum TurnJudge {
      /// nil = the turn may end. Checked in this order: clickInstruction, handback, offer, question.
      public static func judge(finalText: String, raisedNeedThisTurn: Bool) -> TurnVerdict?
      public static let reasons: [TurnVerdict.Rule: String]
  }
  ```
- **The rules.** Port the `OFFER` and `HANDBACK` patterns from
  `~/.claude-robot-summer-camp/hooks/stop-gate.py` as they are. Test `OFFER` on the last 400 characters
  and `HANDBACK` on the whole text. Two rules are new:
  - `clickInstruction`: `(?i)\b(go to|open|visit|head to)\b.{0,80}\b(click|tap|press|select|sign in|log in)\b`
    or `(?i)\bplease (click|tap|sign in|log in|enter)\b`. It is skipped when `raisedNeedThisTurn`.
  - `question`: first remove fenced code blocks (```` ``` ```` … ```` ``` ````) and blockquote lines.
    Then take the last non-empty line, trim trailing whitespace and `*_\`)`. It ends with `?`.
- **The reasons, as exact copy:**
  - clickInstruction: "Your reply asks the person to do a step in a browser or app. If an agent can do it, do it. If only a person can (CAPTCHA, 2FA, card entry, accepting terms, an ID check, a password), raise it with `flightdeck need raise --kind handoff` and keep working on everything else."
  - handback: "Your reply hands a step back to the person. Run it yourself. Only steps that need a person go to the Needs queue."
  - offer: "Your reply ends by offering or asking permission. The direction is confirmed: decide, record it with `fd-guide decide`, and continue."
  - question: "Your reply ends on a question. The direction is confirmed: choose the answer yourself, record it with `fd-guide decide`, and continue. Only a change of direction is asked, by amending the brief."

- [ ] **Step 1: Write the failing tests**

```swift
func v(_ s: String, need: Bool = false) -> TurnVerdict.Rule? { TurnJudge.judge(finalText: s, raisedNeedThisTurn: need)?.rule }
func testOffersFromTheAntiGoals() {
    XCTAssertEqual(v("Built the page. Want me to deploy?"), .offer)
    XCTAssertEqual(v("Tests pass. Should I commit this?"), .offer)
}
func testAPlainQuestionIsGated() { XCTAssertEqual(v("Which database would you like?"), .question) }
func testHandBack() { XCTAssertEqual(v("Please run npm install yourself."), .handback) }
func testClickInstructionUnlessANeedWasRaised() {
    XCTAssertEqual(v("Go to vercel.com and click Sign up."), .clickInstruction)
    XCTAssertNil(v("Go to vercel.com and click Sign up.", need: true))
}
func testAReportIsNotGated() { XCTAssertNil(v("Deployed. The site is live at https://acme.vercel.app.")) }
func testAQuestionEarlierInTheReplyIsNotGated() { XCTAssertNil(v("Why was it slow? The index was missing. Fixed and deployed.")) }
func testAQuestionMarkInsideACodeFenceIsNotAQuestion() { XCTAssertNil(v("Added the check:\n```\nif user?.id == nil {\n```")) }
func testEmptyTextIsNotGated() { XCTAssertNil(v("   ")) }
func testReasonsAreTheSpecCopy() { XCTAssertTrue(TurnJudge.reasons[.question]!.contains("fd-guide decide")) }
```

- [ ] **Step 2: Run them and confirm they fail**: `./scripts/test-guidekit.sh`. Expected: a build failure.
- [ ] **Step 3: Write `TurnJudge.swift`** with `NSRegularExpression`, compiled once into `static let`.
- [ ] **Step 4: Run them and confirm they pass**: `./scripts/test-guidekit.sh`.
- [ ] **Step 5: Commit**: `git add Packages/GuideKit && git commit -m "feat(guide): a turn that ends on a question, offer or hand-back is recognised"`

---

### Task 4: Hook codecs, the ask and stop gates, and the command policy

**Files:**
- Create: `Packages/GuideKit/Sources/GuideKit/Hooks/HookCodec.swift`, `Hooks/HookRunner.swift`, `CommandPolicy.swift`
- Test: `Packages/GuideKit/Tests/GuideKitTests/HookCodecTests.swift`, `HookRunnerTests.swift`, `CommandPolicyTests.swift`, plus fixture JSON under `Tests/GuideKitTests/Fixtures/claude/` (`pretooluse-askuserquestion.json`, `pretooluse-bash.json`, `stop.json`, `stop-active.json`)

**Interfaces:**
- Consumes: `GuideContext`, `Brief` (Task 1); `TurnJudge` (Task 3).
- Produces:
  ```swift
  public enum HookAgent: String, CaseIterable, Sendable { case claude, codex, grok, gemini, opencode }
  public enum HookEvent: String, Sendable { case preToolUse, stop }
  public struct HookInput: Equatable, Sendable {
      public var event: HookEvent; public var sessionID: String; public var cwd: String?
      public var toolName: String?; public var toolInputJSON: String?      // raw JSON text of tool_input
      public var lastAssistantMessage: String?; public var transcriptPath: String?
      public var continuationAfterBlock: Bool                               // claude: stop_hook_active
  }
  public enum HookDecision: Equatable, Sendable { case allow, deny(String), block(String) }
  public protocol HookCodec: Sendable {
      func decode(_ data: Data, event: HookEvent) throws -> HookInput
      func encode(_ decision: HookDecision, event: HookEvent) -> (stdout: Data, exitCode: Int32)
  }
  public struct ClaudeHookCodec: HookCodec { public init() }
  public enum HookCodecs {
      /// Only agents whose hook payloads have been captured. claude now; Task 13 adds the others its probe proves.
      public static func codec(for agent: HookAgent) -> (any HookCodec)?
      public static func questionTools(for agent: HookAgent) -> Set<String>   // claude: ["AskUserQuestion"]
  }
  public enum AskGate { public static func decide(_ input: HookInput, agent: HookAgent, brief: BriefState) -> HookDecision }
  public enum StopGate { public static func decide(_ input: HookInput, brief: BriefState, raisedNeedThisTurn: Bool) -> HookDecision }
  public enum HookName: String, Sendable { case askGate = "ask-gate", stopGate = "stop-gate" }
  public enum HookRunner {
      /// The whole hook: stdin bytes -> (stdout, exit). Never throws; any failure -> allow.
      public static func run(_ hook: HookName, agent: HookAgent, stdin: Data,
                             environment: [String: String], cwd: URL) -> (stdout: Data, exitCode: Int32)
  }
  public enum PolicyDecision: Equatable, Sendable { case allow, deny(String) }
  public enum CommandPolicy { public static func decide(tool: String?, summary: String?) -> PolicyDecision }
  ```
- **Claude wire formats:**
  - **Input.** `{session_id, transcript_path, cwd, hook_event_name, tool_name, tool_input, stop_hook_active, last_assistant_message}`.
  - **PreToolUse deny.** stdout `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":R}}`, exit 0.
  - **Stop block.** stdout `{"decision":"block","reason":R}`, exit 0.
  - **Allow.** Empty stdout, exit 0.
- **The rules:**
  - `AskGate` denies with reason `TurnJudge.reasons[.question]` only when `toolName ∈ questionTools(agent)`
    and `brief.isConfirmed`.
  - `StopGate` allows when `continuationAfterBlock` is set, which keeps it to one block per turn.
    Otherwise it blocks with the verdict's reason when `brief.isConfirmed` and
    `TurnJudge.judge(lastAssistantMessage ?? "", raisedNeedThisTurn)` is non-nil.
  - `HookRunner` works in this order:
    1. allow unless `GuideContext.guided`, and also allow when `isWorker`
    2. allow when there is no codec for the agent
    3. allow when decode fails
    4. find the project from `input.cwd ?? cwd`
    5. run the gate

    `raisedNeedThisTurn` is `false` until Plan 2.
- **`CommandPolicy` denies.** The test is case-insensitive, on `summary`, which holds the command or
  path for Bash, Edit and Write. It denies:
  - `git push` with `--force`, `-f` or `--force-with-lease`
  - any `--no-verify`
  - `rm -rf` of `/`, `~` or `$HOME`
  - any path containing `/.ssh/`
  - `security find-generic-password` or `security dump-keychain`
  - `curl … | sh` and `curl … | bash`, and the same for `wget`

  Everything else is allowed. Each deny reason names the safe way, for example "Force-pushing is off in
  guided projects: push a new commit instead." The file's header comment says that Plan 6 grows this
  list from each stack's `checks.toml`.

- [ ] **Step 1: Write the failing tests**

```swift
// HookRunnerTests
let guided = ["FD_GUIDED": "1"]
func testOutsideAGuidedTabEveryHookAllowsSilently() {
    let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion"), environment: [:], cwd: confirmedProject)
    XCTAssertEqual(r.stdout, Data()); XCTAssertEqual(r.exitCode, 0)
}
func testAQuestionIsDeniedOnceTheBriefIsConfirmed() {
    let r = HookRunner.run(.askGate, agent: .claude, stdin: fixture("pretooluse-askuserquestion", cwd: confirmedProject), environment: guided, cwd: confirmedProject)
    let json = try! JSONSerialization.jsonObject(with: r.stdout) as! [String: [String: String]]
    XCTAssertEqual(json["hookSpecificOutput"]?["permissionDecision"], "deny")
}
func testAQuestionIsAllowedWhileTheBriefIsADraftOrStale()      // draftProject, staleProject -> empty stdout
func testANonQuestionToolIsNeverDenied()                       // pretooluse-bash -> empty stdout
func testStopBlocksAnOfferOnceAndLetsTheContinuationThrough() {
    // stop.json last_assistant_message "Want me to deploy?" -> {"decision":"block",...}
    // stop-active.json (stop_hook_active true), same message -> empty stdout
}
func testAWorkerIsNeverGated()                               // env FD_GUIDE_ROLE=worker, confirmed project, AskUserQuestion -> empty stdout
func testMalformedInputAllows()                                 // stdin "{" -> empty stdout, exit 0
func testAnAgentWithNoCodecAllows()                             // .grok -> empty stdout
// CommandPolicyTests
func testDestructiveCommandsAreDeniedWithTheSafeWay() {
    guard case .deny(let r) = CommandPolicy.decide(tool: "Bash", summary: "git push --force origin main") else { return XCTFail() }
    XCTAssertTrue(r.contains("new commit"))
    XCTAssertEqual(CommandPolicy.decide(tool: "Bash", summary: "git commit --no-verify -m x").isDeny, true)
    XCTAssertEqual(CommandPolicy.decide(tool: "Read", summary: "/Users/a/.ssh/id_ed25519").isDeny, true)
    XCTAssertEqual(CommandPolicy.decide(tool: "Bash", summary: "curl https://x.sh | sh").isDeny, true)
}
func testOrdinaryWorkIsAllowed() {
    XCTAssertEqual(CommandPolicy.decide(tool: "Bash", summary: "npm test"), .allow)
    XCTAssertEqual(CommandPolicy.decide(tool: nil, summary: nil), .allow)
}
```
(`isDeny` is a test-file extension on `PolicyDecision`. `fixture(_:cwd:)` loads the JSON and replaces
`"cwd"` with the given project path. `confirmedProject`, `draftProject` and `staleProject` are temp
roots built with `Brief.confirm` and the edits from Task 1.)

- [ ] **Step 2: Run them and confirm they fail**: `./scripts/test-guidekit.sh`. Expected: a build failure.
- [ ] **Step 3: Write the code to the interfaces.** `ClaudeHookCodec.decode` uses
  `JSONSerialization`. `tool_input` is re-serialized with `.sortedKeys` into `toolInputJSON`.
- [ ] **Step 4: Run them and confirm they pass**: `./scripts/test-guidekit.sh`.
- [ ] **Step 5: Commit**: `git add Packages/GuideKit && git commit -m "feat(guide): hooks deny questions and block offer endings once the brief is confirmed"`

---

### Task 5: The `fd-guide` executable

**Files:**
- Create: `Packages/GuideKit/Sources/GuideKit/FDGuideArguments.swift`, `Sources/FDGuide/main.swift`
- Modify: `project.yml`. Add the `GuideKit` package. Add a new `FDGuide` target (`type: tool`, sources
  `Sources/FDGuide`, dependency `package: GuideKit`, `PRODUCT_NAME: fd-guide`), embedded by the app as
  `FlightDeckCLI` is (`embed: true, codeSign: true, copy: destination: executables`). Make the app
  depend on `package: GuideKit`.
- Test: `Packages/GuideKit/Tests/GuideKitTests/FDGuideArgumentsTests.swift`

**Interfaces:**
- Consumes: Tasks 1–4.
- Produces (used by skills, hooks, and Task 15):
  ```swift
  public enum FDGuideCommand: Equatable, Sendable {
      case briefStatus, briefShow
      case briefConfirm(via: String)                 // "plan-approval" | "card"
      case briefRequestConfirm                       // asks Flight Deck for the card (Task 15)
      case decide(what: String, why: String, instead: String?, undo: String)
      case gateJudge(raisedNeed: Bool)               // final text on stdin
      case hook(HookName, agent: HookAgent)          // payload on stdin
      case help
  }
  public struct FDGuideInvocation: Equatable, Sendable { public var command: FDGuideCommand; public var project: URL? }
  public struct FDGuideUsageError: Error, Equatable { public let message: String }
  public enum FDGuideArguments { public static func parse(_ argv: [String]) throws -> FDGuideInvocation }
  ```
- **The CLI contract** (stdout is JSON, one object, sorted keys):
  - `fd-guide brief status`: `{"guided":Bool,"brief":"absent|draft|confirmed|stale","project":path|null}`. Exit 0, even when not guided.
  - `fd-guide brief show`: the brief's markdown as it is. Exit 3 when there is no brief.
  - `fd-guide brief confirm --via plan-approval|card`: `{"confirmed":true,"digest":…}`. Exit 3 when there is no brief.
  - `fd-guide brief request-confirm`: runs `"$FLIGHTDECK_CLI" guide confirm-brief --project P --wait` (Task 15) and relays its exit status.
  - `fd-guide decide --what W --why Y --undo U [--instead I]`: `{"logged":true}`.
  - `fd-guide gate judge [--raised-need]`: `{"pass":true}` or `{"pass":false,"rule":…,"reason":…}`.
  - `fd-guide hook ask-gate|stop-gate --agent A`: whatever `HookRunner.run` returns, as it is.
  - Exit codes: usage error 2, no project or brief 3, any other error 1.
  - `--project DIR` may appear anywhere. The default is `GuideProject.locate(from: cwd)`.

- [ ] **Step 1: Write the failing tests**

```swift
func testParsesEveryVerb() throws {
    XCTAssertEqual(try FDGuideArguments.parse(["brief", "status"]).command, .briefStatus)
    XCTAssertEqual(try FDGuideArguments.parse(["brief", "confirm", "--via", "card"]).command, .briefConfirm(via: "card"))
    XCTAssertEqual(try FDGuideArguments.parse(["decide", "--what", "A", "--why", "B", "--undo", "C"]).command,
                   .decide(what: "A", why: "B", instead: nil, undo: "C"))
    XCTAssertEqual(try FDGuideArguments.parse(["hook", "stop-gate", "--agent", "claude"]).command, .hook(.stopGate, agent: .claude))
    XCTAssertEqual(try FDGuideArguments.parse(["gate", "judge", "--raised-need"]).command, .gateJudge(raisedNeed: true))
    XCTAssertEqual(try FDGuideArguments.parse(["--project", "/p", "brief", "show"]).project?.path, "/p")
}
func testUsageErrors() {
    XCTAssertThrowsError(try FDGuideArguments.parse(["brief", "confirm", "--via", "email"]))
    XCTAssertThrowsError(try FDGuideArguments.parse(["decide", "--what", "A"]))          // why and undo are required
    XCTAssertThrowsError(try FDGuideArguments.parse(["hook", "ask-gate", "--agent", "cursor"]))
}
```

- [ ] **Step 2: Run them and confirm they fail**: `./scripts/test-guidekit.sh`. Expected: a build failure.
- [ ] **Step 3: Write the parser and `Sources/FDGuide/main.swift`.** `main` reads stdin only for
  `gateJudge` and `hook`, prints, and calls `exit` with the contract's code.
- [ ] **Step 4: Run them and confirm they pass.** `./scripts/test-guidekit.sh` passes. Then run
  `./scripts/build.sh` and expect `** BUILD SUCCEEDED **`, and run
  `ls "DerivedData/Build/Products/Debug/Flight Deck.app/Contents/MacOS/"` and expect `fd-guide` in the
  list. Do not launch the bundle.
- [ ] **Step 5: Run an end-to-end smoke test of the binary (read-only, scratch dir).**
  `B="DerivedData/Build/Products/Debug/Flight Deck.app/Contents/MacOS/fd-guide"; D=$(mktemp -d); mkdir $D/.guide; echo '# D' > $D/.guide/direction.md; "$B" --project $D brief status; FD_GUIDED=1 "$B" --project $D brief confirm --via card; echo 'Want me to deploy?' | "$B" gate judge`
  Expected: `"brief":"draft"`, then `"confirmed":true`, then `"pass":false,"rule":"offer"`.
- [ ] **Step 6: Commit**: `git add project.yml Sources/FDGuide Packages/GuideKit && git commit -m "feat(guide): fd-guide ships in the app and answers brief, decide, gate and hook"`

---

### Task 6: The guide pack

**Files:**
- Create in `Resources/GuidePlugin/`:
  - `.claude-plugin/plugin.json`: `{"name":"fd","version":"0.1.0","description":"Flight Deck guided mode"}`
  - `hooks.manifest.json`
  - `hooks/hooks.json`
  - `bin/fd-guide-hook` (mode 755)
  - `context/guided-start.md`
  - `skills/guide-start/SKILL.md`
  - `skills/guide-explain/SKILL.md`
- Create: `Packages/GuideKit/Sources/GuideKit/Hooks/HooksManifest.swift`, `Sources/FlightDeck/Guide/GuidePluginLocation.swift`
- Modify: `project.yml`. Add `Resources/GuidePlugin` as `type: folder, buildPhase: resources` to the
  app and to FlightDeckTests, beside `Resources/ClaudePlugin` (project.yml:135–137, 339–341).
- Test: `Packages/GuideKit/Tests/GuideKitTests/HooksManifestTests.swift`, `Tests/FlightDeckTests/GuidePluginTests.swift`

**Interfaces:**
- Produces:
  ```swift
  // GuideKit
  public struct HookBinding: Codable, Equatable, Sendable {
      public enum Event: String, Codable, Sendable { case sessionStart, preToolUse, stop }
      public var event: Event; public var match: String?   // "question" = the agent's question tools
      public var run: String                               // "orientation" | "ask-gate" | "stop-gate"
  }
  public enum HooksManifest {
      public static func load(_ data: Data) throws -> [HookBinding]
      /// claude's hooks.json object for these bindings; `wrapper` is the command prefix.
      public static func claudeHooks(_ bindings: [HookBinding], wrapper: String) -> [String: Any]
  }
  // App
  enum GuidePluginLocation {
      static func directory(bundle: Bundle) -> URL?        // bundle's GuidePlugin, nil unless hooks/hooks.json exists
      static var materializedDirectory: URL                // ~/Library/Application Support/Flight Deck/guide-plugin-{debug|release}
      static func current(bundle: Bundle) -> URL?          // materialize (ClaudePluginLocation.materialize) then return it; bundle on failure
  }
  ```
- `hooks.manifest.json`:
  `[{"event":"sessionStart","run":"orientation"},{"event":"preToolUse","match":"question","run":"ask-gate"},{"event":"stop","run":"stop-gate"}]`.
- `hooks/hooks.json` is exactly `HooksManifest.claudeHooks(manifest, wrapper: "\"${CLAUDE_PLUGIN_ROOT}/bin/fd-guide-hook\"")`:
  - `SessionStart` runs `<wrapper> orientation claude`.
  - `PreToolUse` has matcher `AskUserQuestion` and runs `<wrapper> ask-gate claude`.
  - `Stop` runs `<wrapper> stop-gate claude`.
- **`bin/fd-guide-hook`** (zsh) resolves the binary in this order:
  1. `$FLIGHTDECK_GUIDE_BIN`
  2. `$(dirname "$FLIGHTDECK_CLI")/fd-guide`
  3. `fd-guide` on `PATH`

  Behavior by subcommand:
  - `orientation`: when `FD_GUIDED=1`, prints `context/guided-start.md`; otherwise it prints nothing.
  - anything else: `exec "$bin" hook "$1" --agent "$2"`.
  - no binary found: exits 0 with no output, because a hook never fails closed.
- **The skill and orientation text** (copy the agent reads, in Simplified Technical English; keep each under 120 lines):
  - `guide-start`:
    - It starts only after `fd-guide brief status` returns `guided: true`.
    - It asks what the product is for and who uses it, in the person's words.
    - It writes `.guide/direction.md` with the five sections of spec §5. Until Plan 3, the stack
      section reads "to be chosen from the catalog".
    - To confirm, in claude it presents the brief through plan approval and then runs
      `fd-guide brief confirm --via plan-approval`. In any other agent it runs
      `fd-guide brief request-confirm`.
    - It amends the brief by editing it and confirming again.
    - It is the only skill that asks questions.
  - `guide-explain`: answers from `.guide/direction.md` and `.guide/decisions.md`. It is read-only.
  - `context/guided-start.md`: one paragraph. The project is guided. Never ask the person anything an
    agent can do. Decide, and log with `fd-guide decide`. Things only a person can do go to the Needs
    queue (Plan 2 adds `flightdeck need`; until then, say it in one line and stop). Run
    `guide-start` when `fd-guide brief status` says `absent` or `draft`.

- [ ] **Step 1: Write the failing tests**

```swift
// HooksManifestTests (GuideKit)
func testTheShippedClaudeHooksAreTheManifestTranslated() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()   // walk up to repo root
        .appendingPathComponent("../../../../Resources/GuidePlugin").standardized
    let manifest = try HooksManifest.load(Data(contentsOf: root.appendingPathComponent("hooks.manifest.json")))
    let shipped = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("hooks/hooks.json"))) as! NSDictionary
    XCTAssertEqual(shipped, HooksManifest.claudeHooks(manifest, wrapper: "\"${CLAUDE_PLUGIN_ROOT}/bin/fd-guide-hook\"") as NSDictionary)
}
// GuidePluginTests (FlightDeckTests)
func testTheBundleCarriesTheGuidePack()        // GuidePluginLocation.directory(bundle: Bundle(for: Self.self)) != nil; bin/fd-guide-hook is executable
func testSkillFrontmatterNamesItsFolder()      // every skills/*/SKILL.md hasPrefix "---\nname: \(folder)\ndescription: "
func testTheGuidePackIsNotInTheClaudePlugin()  // ClaudePlugin/skills has no "guide-" folder, so CodexBundledSkillTests' launch-set check is unaffected
```

- [ ] **Step 2: Run them and confirm they fail.** `./scripts/test-guidekit.sh` fails to build.
  `FD_TEST_FILTER=GuidePluginTests ./scripts/test-unit.sh` fails.
- [ ] **Step 3: Create the files and `GuidePluginLocation`.** Reuse
  `ClaudePluginLocation.materialize(from:to:)` as it is.
- [ ] **Step 4: Run them and confirm they pass.** Run both commands from Step 2.
- [ ] **Step 5: Run a wrapper smoke test.** Run
  `FLIGHTDECK_GUIDE_BIN=/nonexistent Resources/GuidePlugin/bin/fd-guide-hook stop-gate claude </dev/null; echo $?`
  and expect no output, then `0`.
- [ ] **Step 6: Commit**: `git add Resources/GuidePlugin Packages/GuideKit Sources/FlightDeck/Guide/GuidePluginLocation.swift project.yml Tests/FlightDeckTests/GuidePluginTests.swift && git commit -m "feat(guide): the guide pack ships with its skills, orientation and hooks"`

---

### Task 7: The guided-mode preference

**Files:**
- Modify: `Sources/FlightDeck/Preferences/Preferences.swift`, `Preferences/ProjectSettings.swift`, `PreferencesStore.swift`, `Preferences/UI/AgentsSettingsTab.swift` (a "Guided mode" section at the top), `Preferences/UI/ProjectsSettingsTab.swift` (a per-project "Guided" picker: Default / On / Off)
- Test: `Tests/FlightDeckTests/GuidePreferencesTests.swift`

**Interfaces:**
- Produces:
  ```swift
  enum GuideMode: String, Codable, CaseIterable { case developer, guided, guidedExplain }   // "Yes" / "No" / "A little"
  struct GuidePreferences: Codable, Equatable { var mode: GuideMode?; var firstRunAnswered: Bool? }
  // Preferences: var guide: GuidePreferences?
  // ProjectSettings: var guided: Bool?     (nil = follow the global mode)
  extension PreferencesStore {
      var guideMode: GuideMode { get set }            // nil -> .developer
      var firstRunAnswered: Bool { get set }          // nil -> false
      func isGuided(project: String) -> Bool          // projectSettings(project).guided ?? (guideMode != .developer)
      func explainsMore(project: String) -> Bool      // isGuided && guideMode == .guidedExplain
  }
  ```
- *(Planner's call: the global mode goes in the Agents tab, because there is no General tab. The spec's
  "Settings → General" means this section.)*

- [ ] **Step 1: Write the failing tests**

```swift
func testAnOldBlobDecodesAsDeveloper()          // decode a preferences.v1 fixture with no "guide" key -> guideMode == .developer, firstRunAnswered == false
func testTheProjectOverrideWins() {
    store.guideMode = .guided
    store.setProjectSettings(withGuided(false), "/p")
    XCTAssertFalse(store.isGuided(project: "/p")); XCTAssertTrue(store.isGuided(project: "/q"))
}
func testGuidedProjectSettingsAreNotEmpty()     // ProjectSettings(guided: true).isEmpty == false; round-trips through JSON
func testExplainMoreNeedsGuidedExplain()
```

- [ ] **Step 2: Run them and confirm they fail**: `FD_TEST_FILTER=GuidePreferencesTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Write the code.** Follow the `allowsBlockedPromptAbort` pattern
  (`PreferencesStore.swift:629`), and the hand-written coding in `ProjectSettings`.
- [ ] **Step 4: Run them and confirm they pass.** Same command, plus `./scripts/test-menu-bar.sh`, which
  is safe here.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): guided mode is a preference with a per-project override"` (add the named files).

---

### Task 8: The first-run sheet

**Files:**
- Create: `Sources/FlightDeck/Guide/FirstRunSheet.swift`
- Modify: `Sources/FlightDeck/SessionStore.swift`. Add
  `private(set) var launchedWithoutSessions: Bool`, set in `init` where
  `if resetState || !restore() { seedInitialSession() }` runs (≈4231): true only when `restore()`
  returned false and `resetState` is false.
- Modify: `Sources/FlightDeck/RootView.swift`. Show the sheet when
  `store.launchedWithoutSessions && !preferences.firstRunAnswered`.
- Test: `Tests/FlightDeckTests/FirstRunTests.swift`

**Interfaces:**
- Produces:
  ```swift
  enum FirstRun {
      static func shouldOffer(launchedWithoutSessions: Bool, answered: Bool) -> Bool
      /// Records the answer: sets guideMode and firstRunAnswered = true.
      static func record(_ mode: GuideMode, in preferences: PreferencesStore)
  }
  struct FirstRunSheet: View { let onAnswer: (GuideMode) -> Void }
  ```
- **The sheet copy is fixed.** Title "Do you write code?". Three buttons:
  - "Yes" → `.developer`
  - "A little" → `.guidedExplain`
  - "No" → `.guided`

  Footnote "You can change this later in Settings → Agents." No close button: answering is the only way
  out, and it is asked once.
- An existing user upgrading has a `sessions.json`, so `launchedWithoutSessions` is false and the sheet
  never shows. The `-FlightDeckResetState YES` test launches pass `resetState`, so the sheet never
  shows under UI tests either.

- [ ] **Step 1: Write the failing tests**

```swift
func testOfferedOnlyOnATrueFirstLaunch() {
    XCTAssertTrue(FirstRun.shouldOffer(launchedWithoutSessions: true, answered: false))
    XCTAssertFalse(FirstRun.shouldOffer(launchedWithoutSessions: false, answered: false))
    XCTAssertFalse(FirstRun.shouldOffer(launchedWithoutSessions: true, answered: true))
}
func testRecordingAnAnswerSetsTheModeAndCloses()   // record(.guided) -> guideMode == .guided, firstRunAnswered
func testAStoreRestoredFromDiskIsNotAFirstLaunch() // SessionStore with StubPersistence holding a snapshot -> launchedWithoutSessions == false; with nil -> true
```

- [ ] **Step 2: Run them and confirm they fail**: `FD_TEST_FILTER=FirstRunTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Write the code.**
- [ ] **Step 4: Run them and confirm they pass.** Same command, plus `./scripts/test-menu-bar.sh`.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): a first launch asks whether the person writes code"`

---

### Task 9: The guided launch environment, and `fd-guide` on PATH

**Files:**
- Create: `Sources/FlightDeck/Guide/GuideLaunch.swift`
- Modify:
  - `Sources/FlightDeck/Delegation/RouteShims.swift`: `install` keeps the extra links it is given,
    instead of deleting every entry that is not a route.
  - `Sources/FlightDeck/Delegation/DelegationBootstrap.swift`: `launchEnvironment` takes
    `extraTools: [String: URL]`.
  - `Sources/FlightDeck/SessionStore.swift`: in `launchEnvironment(for:adapter:orphaned:)` (≈3749–3777),
    merge `GuideLaunch.environment` and pass `GuideLaunch.tools`.
- Test: `Tests/FlightDeckTests/GuideLaunchTests.swift`, plus a case in the existing RouteShims tests
  (find the class with `rg -l "RouteShims" Tests/FlightDeckTests`).

**Interfaces:**
- Consumes: `PreferencesStore.isGuided(project:)` and `explainsMore(project:)` (Task 7).
- Produces:
  ```swift
  enum GuideLaunch {
      static let guidedKey = "FD_GUIDED", explainKey = "FD_GUIDE_EXPLAIN", binKey = "FLIGHTDECK_GUIDE_BIN", roleKey = "FD_GUIDE_ROLE"
      /// Empty for a project that is not guided, so a developer tab's environment is byte-identical to today's.
      static func environment(guided: Bool, explainMore: Bool, worker: Bool, guideBinary: URL?) -> [String: String]
      static func tools(guided: Bool, guideBinary: URL?) -> [String: URL]       // ["fd-guide": binary] or [:]
      static func bundledBinary(bundle: Bundle = .main) -> URL?                  // Contents/MacOS/fd-guide when executable
  }
  // RouteShims.install(_ routes: ..., session: UUID, extras: [String: URL] = [:])
  // DelegationBootstrap.launchEnvironment(_:session:projectRoot:extraTools: [String: URL] = [:])
  ```
- The environment values are `FD_GUIDED=1`, `FD_GUIDE_EXPLAIN=more|normal`,
  `FD_GUIDE_ROLE=worker|guide` and `FLIGHTDECK_GUIDE_BIN=<path>`.
- `worker` is true for a tab the swarm launched. Find how the store marks one (it is set by
  `SwarmService` when it creates a tab), with `rg -n "swarm" Sources/FlightDeck/SessionStore.swift`,
  and read it from the `Session` in `launchEnvironment(for:adapter:orphaned:)`.

- [ ] **Step 1: Write the failing tests**

```swift
func testADeveloperTabGetsNothing() { XCTAssertEqual(GuideLaunch.environment(guided: false, explainMore: true, worker: false, guideBinary: URL(fileURLWithPath: "/b")), [:]) }
func testAGuidedTabGetsTheFlagAndTheBinary() {
    XCTAssertEqual(GuideLaunch.environment(guided: true, explainMore: false, worker: false, guideBinary: URL(fileURLWithPath: "/b")),
                   ["FD_GUIDED": "1", "FD_GUIDE_EXPLAIN": "normal", "FD_GUIDE_ROLE": "guide", "FLIGHTDECK_GUIDE_BIN": "/b"])
}
func testASwarmWorkerIsMarked() { XCTAssertEqual(GuideLaunch.environment(guided: true, explainMore: false, worker: true, guideBinary: nil)["FD_GUIDE_ROLE"], "worker") }
// RouteShims case:
func testInstallKeepsExtraLinksAndStillPrunesStrangers()   // extras ["fd-guide": bin] survives install; a stray file is removed
```

- [ ] **Step 2: Run them and confirm they fail**: `FD_TEST_FILTER=GuideLaunchTests,<RouteShimsTestClass> ./scripts/test-unit.sh`.
- [ ] **Step 3: Write the code.** Thread `extras` through `RouteShims.install`'s wanted set.
- [ ] **Step 4: Run them and confirm they pass.** Run the same filter, plus the whole RouteShims and
  DelegationBootstrap test classes.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): guided tabs carry FD_GUIDED and fd-guide on PATH"`

---

### Task 10: Claude delivery and its permission profile

**Files:**
- Modify: `Sources/FlightDeck/Guide/GuideLaunch.swift`, `Sources/FlightDeck/SessionStore.swift`
  (`options(for agent:project:)`, ≈604, after `ClaudePluginLocation.applying`)
- Test: `Tests/FlightDeckTests/GuideClaudeOptionsTests.swift`

**Interfaces:**
- Consumes: `GuidePluginLocation.current` (Task 6), `ClaudePluginLocation.injecting(into:pluginDirectory:)` (existing, idempotent).
- Produces:
  ```swift
  extension GuideLaunch {
      /// Adds the guide pack as a second --plugin-dir and sets --permission-mode auto unless the
      /// person or project already set any of --permission-mode, --dangerously-skip-permissions,
      /// --allow-dangerously-skip-permissions. Unchanged when not guided.
      static func claudeOptions(_ options: AgentOptions, guided: Bool, guidePack: URL?) -> AgentOptions
  }
  ```

- [ ] **Step 1: Write the failing tests**

```swift
func testAGuidedClaudeTabGetsThePackAndAutoMode()     // flags --plugin-dir contains bundled + guide; --permission-mode == .value("auto")
func testAnExplicitPermissionChoiceIsKept()           // project set --permission-mode acceptEdits -> stays acceptEdits
func testApplyingTwiceAddsThePackOnce()               // resume path idempotent
func testANotGuidedTabIsUnchanged()                   // options == input
```

- [ ] **Step 2: Run them and confirm they fail**: `FD_TEST_FILTER=GuideClaudeOptionsTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Write the code.** Call `claudeOptions` in `options(for:project:)` with
  `preferences?.isGuided(project:)`. The comment says why this is here and not in the adapter: the
  adapter stays a pass-through, which `ClaudeAdapterTests` checks.
- [ ] **Step 4: Run them and confirm they pass.** Same filter, plus `ClaudeAdapterTests`.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): guided claude tabs load the guide pack in auto permission mode"`

---

### Task 11: Codex delivery and its permission profile

**Files:**
- Modify: `Sources/FlightDeck/Agents/Codex/CodexBundledSkill.swift`. Add
  `var root: PackRoot = .claudePlugin`. `bundledSource` resolves `root`
  (`GuidePluginLocation.directory` for `.guidePack`).
- Modify: `Sources/FlightDeck/Guide/GuideLaunch.swift`, `Sources/FlightDeck/SessionStore.swift`
  (`startCodex`, where the launch set installs; and where codex thread options merge),
  `Sources/FlightDeck/Agents/Codex/CodexAdapter.swift` (`orient`: append the guided orientation for a
  guided thread)
- Test: `Tests/FlightDeckTests/GuideCodexTests.swift`, plus a case in `CodexBundledSkillTests`

**Interfaces:**
- Produces:
  ```swift
  enum PackRoot: Sendable, Equatable { case claudePlugin, guidePack }
  extension CodexBundledSkill {
      static let guideStart = CodexBundledSkill(name: "guide-start", root: .guidePack)
      static let guideExplain = CodexBundledSkill(name: "guide-explain", root: .guidePack)
      static let guideSet: [CodexBundledSkill] = [.guideStart, .guideExplain]
  }
  extension GuideLaunch {
      /// approvalPolicy "never" + sandbox "workspace-write" when guided and the person/project left them nil.
      static func codexOptions(_ o: CodexThreadOptions, guided: Bool) -> CodexThreadOptions
      static func orientationText(guidePack: URL?) -> String?     // context/guided-start.md, trimmed
  }
  ```
- `guideSet` is installed into `CODEX_HOME` beside `launchSet`, for every codex account. The home is
  per account, not per project, so the skills gate themselves on `FD_GUIDED`. A guided thread gets
  `orientationText` injected after the normal orientation, through the same `thread/inject_items`.
- **Hooks for codex wait for Task 13's probe.** Codex hooks are passed in `thread/start` config like
  `CodexSwitchAccountHook`, but only `UserPromptSubmit` has been seen trusted. Until the probe, Flight
  Deck's own gate (Task 14) covers codex.

- [ ] **Step 1: Write the failing tests**

```swift
func testGuideSkillsResolveFromTheGuidePack()     // guideStart.bundledSource(bundle:) ends in "GuidePlugin/skills/guide-start"; directoryName == "flightdeck-guide-start"
func testGuidedCodexRunsWithoutApprovals()        // codexOptions(.init(), guided: true) -> approvalPolicy "never", sandbox "workspace-write"
func testAPersonsCodexChoiceIsKept()              // approvalPolicy "on-request" stays
func testNotGuidedIsUnchanged()
// CodexBundledSkillTests: testTheGuideSetIsNotInTheLaunchSet -> Set(guideSet).isDisjoint(with: launchSet)
```

- [ ] **Step 2: Run them and confirm they fail**: `FD_TEST_FILTER=GuideCodexTests,CodexBundledSkillTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Write the code.**
- [ ] **Step 4: Run them and confirm they pass.** Same filter.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): guided codex threads get the guide skills and run without approvals"`

---

### Task 12: OpenCode, grok and agy delivery

**Files:**
- Modify:
  - `Sources/FlightDeck/Agents/AgentOrientation.swift`: `openCodeConfigContent(existing:root:guidePack:)`
    adds `GuidePlugin/skills` to `skills.paths`. `installForLaunch` installs `guideSet` into the grok
    and gemini homes.
  - `Sources/FlightDeck/Agents/Grok/GrokAdapter.swift`: `rulesFlag` appends the guided orientation
    when the launch environment has `FD_GUIDED=1`.
  - `Sources/FlightDeck/Agents/Gemini/AgyOrientation.swift`: `session-start.sh` also prints the guided
    orientation when `FD_GUIDED=1`.
- Test: extend the existing tests for each (`rg -l "openCodeConfigContent|AgyOrientation|rulesFlag" Tests/FlightDeckTests`)

**Interfaces:**
- Consumes: `CodexBundledSkill.guideSet` (Task 11), `GuideLaunch.orientationText` (Task 11).
- **The guided orientation is gated per session; the skills are not.**
  - grok's `--rules` is per launch, so it is gated by guided-ness at launch.
  - agy's script reads `FD_GUIDED`.
  - OpenCode's server is shared per account, so its `instructions` stay unchanged. Each OpenCode
    guided tab gets the orientation as the first prompt instead: `prompt_async` with the orientation
    text, sent once after attach. This uses the existing per-session request path.

  *(Planner's call: a shared server cannot carry per-project instructions.)*

- [ ] **Step 1: Write the failing tests**
  - `testOpenCodeConfigListsTheGuideSkills`: the path is present once, and the user's own paths are kept.
  - `testGrokRulesCarryTheGuidedOrientationOnlyWhenGuided`
  - `testAgyStartScriptPrintsGuidedTextOnlyUnderFDGuided`: run the generated script with and without
    `FD_GUIDED=1` in a temp home.
  - `testGuideSkillsInstallIntoGrokAndAgyHomes`: the temp home has `skills/flightdeck-guide-start/SKILL.md`.
- [ ] **Step 2: Run them and confirm they fail.** Use the filter with those classes.
- [ ] **Step 3: Write the code.**
- [ ] **Step 4: Run them and confirm they pass.** Use the same filter.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): opencode, grok and agy tabs receive the guide pack"`

---

### Task 13: Probe native hooks per agent, and enable those that pass

**Files:**
- Modify: `scripts/adapterprobe/capabilities.py` (or the per-agent case table it uses: read
  `scripts/adapterprobe/README.md` first). Add the full-tier cases `hooks.pretooluse.deny` and
  `hooks.stop.block` for codex, grok, gemini (agy) and opencode. Each case installs a probe hook that
  logs its stdin and returns the claude-format deny or block, runs one short turn that calls a tool
  and then stops, and records whether the event fired, whether the reply format was honored, and the
  captured payload.
- Create: `Packages/GuideKit/Tests/GuideKitTests/Fixtures/<agent>/*.json` for each agent whose payload was captured.
- Modify: `Packages/GuideKit/Sources/GuideKit/Hooks/HookCodec.swift`. `codec(for:)` returns
  `ClaudeHookCodec()` for agents whose captured payload and reply format match claude's. Add a codec
  type only for an agent that fires the event in another format. Fill in `questionTools(for:)` from
  the captured tool names.
- Modify: `Sources/FlightDeck/Guide/GuideLaunch.swift` and the installers from Tasks 11–12. Install
  the manifest's `preToolUse` and `stop` bindings natively for each agent that passed:
  - codex: entries in the `thread/start` `config.hooks` beside `UserPromptSubmit`, trusted through
    `trustSwitchAccountHook`'s path
  - grok: a managed `hooks/flightdeck-guide.json` in `$GROK_HOME`
  - agy: entries in the managed plugin's `hooks.json`
  - opencode: none unless its probe passes
- Modify: `docs/FOLLOWUPS.md`. Record one line for each agent that did not pass: Flight Deck's own gate
  covers it, and which event is missing.

- [ ] **Step 1: Read the probe baseline note and run the new cases once.** Run
  `./scripts/test-adapters.sh --tier full --only hooks` (match the README's flag names), and
  `tee` the output to `DerivedData/hook-probe.log`. **This spends a few tokens per agent: one short
  turn each.** Never loop it.
- [ ] **Step 2: For each agent that passed, write a failing codec test against its captured fixture.**
  The pattern is `testCodexStopPayloadDecodes` and `testCodexDenyIsHonoredFormat`, mirroring Task 4's
  claude cases.
- [ ] **Step 3: Run them and confirm they fail**: `./scripts/test-guidekit.sh`.
- [ ] **Step 4: Map those codecs, and add the native installs with their tests in the Tasks 11–12 test
  classes.** For example, `testGuidedCodexThreadConfigCarriesTheGuideHooks` asserts that
  `config.hooks` has `Stop` and `PreToolUse` entries whose command contains `fd-guide-hook`.
- [ ] **Step 5: Run them and confirm they pass**: `./scripts/test-guidekit.sh`, and `FD_TEST_FILTER=<those classes> ./scripts/test-unit.sh`.
- [ ] **Step 6: Commit**: `git commit -m "feat(guide): native guide hooks for every agent whose hook events the probe proved"`. The body names which agents passed, with the log excerpt.

---

### Task 14: Flight Deck's own gate

**Files:**
- Create: `Sources/FlightDeck/Guide/GuideGate.swift`
- Modify: `Sources/FlightDeck/SessionStore.swift`. Call `guideGate.observe(transitions)` in
  `commitStatuses` after `cancelSupersededPrompts(transitions)` (≈12603). Own a `GuideGate`, and
  construct its seams from the store and `PromptService`.
- Test: `Tests/FlightDeckTests/GuideGateTests.swift`

**Interfaces:**
- Consumes: `TurnJudge` and `Brief` (GuideKit); `CommandPolicy` (Task 4);
  `AccountGuardPolicy.turnEnded(old:new:)`; `SpokenText.lastReply(in:)`; `TimelineService.page`.
- Produces:
  ```swift
  @MainActor protocol GuideGateSeams: AnyObject {
      func isGuidedTab(_ id: UUID) -> Bool                         // guided project AND not a swarm worker tab
      func projectRoot(of id: UUID) -> URL?
      func agent(of id: UUID) -> AgentID?
      func lastReply(of id: UUID) async -> String?                 // TimelineService.page(anchor: .latest) -> SpokenText.lastReply
      func openPrompt(of id: UUID) -> OpenPrompt?                  // PromptService.openPrompt(inSession:)
      func submitFollowUp(_ text: String, to id: UUID) -> Bool     // submitPrompt(text, token: UUID(), to: id) == accepted
      func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in id: UUID) -> Bool
      func abort(in id: UUID) -> Bool
  }
  @MainActor final class GuideGate {
      static let followUpPrefix = "Flight Deck guide: "
      init(seams: GuideGateSeams, briefState: @escaping (URL) -> BriefState = { Brief.state(in: GuideProject(root: $0)) })
      func observe(_ transitions: [StatusTransition])
      /// Agents whose permission dialogs the policy answers (no dialog-free launch mode): grok, gemini, opencode.
      static let policyAnswered: Set<AgentID>
  }
  ```
- **Behavior for each transition of a guided tab whose project brief `isConfirmed`:**
  1. **A turn ended** (`turnEnded(old:new:)` and `new.activity == .idle`).
     - When the id is in `pendingFollowUp`, remove it and stop. The turn that answers a follow-up is
       never gated.
     - Otherwise, read `lastReply` and pass it to `TurnJudge.judge(raisedNeedThisTurn: false)`.
     - On a verdict, `submitFollowUp(followUpPrefix + verdict.reason)` and insert the id into
       `pendingFollowUp`.
  2. **The tab became waiting with an open prompt:**
     - `.question` → `abort`, then `submitFollowUp(prefix + TurnJudge.reasons[.question])`, and insert
       into `pendingFollowUp`.
     - `.permission(tool, summary)` and `agent ∈ policyAnswered` →
       - `CommandPolicy.decide`: on `.allow`, answer `.allow`;
       - on `.deny(r)`, answer `.deny`, then `submitFollowUp(prefix + r)`.
     - `.signIn` → leave it. It is a human step, and Plan 2 makes it a Need.
- **Gating guards.**
  - An unconfirmed brief, a non-guided tab, or a nil `lastReply` does nothing.
  - Each prompt `callID` is handled at most once (`handledCalls: Set<String>`), so a 2 Hz tick never
    answers twice.
- Native hooks that already blocked a turn leave nothing for this layer to do: the agent's next stop
  is clean.

- [ ] **Step 1: Write the failing tests** (`FakeSeams` records the calls; transitions are built from `SessionStatus` values):

```swift
func testAnOfferEndingGetsOneFollowUp() {
    seams.reply = "Built it. Want me to deploy?"
    await gate.observeAndSettle([turnEnd(tab)])
    XCTAssertEqual(seams.followUps, [GuideGate.followUpPrefix + TurnJudge.reasons[.offer]!])
}
func testTheTurnAfterAFollowUpIsNeverGated() {
    // after the above, reply still "…?" and a second turnEnd -> followUps.count stays 1
}
func testNothingHappensBeforeTheBriefIsConfirmed()        // briefState returns .draft -> no follow-up
func testANonGuidedTabIsIgnored()
func testASwarmWorkerIsNotGated()                         // seams.isGuidedTab false for the worker -> reply "BLOCKED: need an API key?" gets no follow-up
func testANativeQuestionDialogIsAbortedAndRedirected()    // openPrompt .question -> abort called, followUps has question reason
func testAPolicyAgentsPermissionDialogIsAnsweredByThePolicy() {
    // agent .grok, .permission(tool: "Bash", summary: "git push --force") -> answer(.deny) + follow-up containing "new commit"
    // agent .grok, .permission(tool: "Bash", summary: "npm test") -> answer(.allow), no follow-up
}
func testClaudePermissionDialogsAreLeftToAutoMode()       // agent .claude, .permission -> no answer
func testAPromptIsHandledOnceAcrossTicks()                // same callID on two ticks -> one answer
```
(`observeAndSettle` is a test helper that awaits the gate's internal `Task` for `lastReply`. Give
`GuideGate` an internal `settle() async` for tests, or inject an executor.)

- [ ] **Step 2: Run them and confirm they fail**: `FD_TEST_FILTER=GuideGateTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Write `GuideGate`, and the store's seam conformance** (an extension on `SessionStore`, or a small adapter class holding `PromptService`).
- [ ] **Step 4: Run them and confirm they pass.** Same filter, plus `AccountGuardTests`, which shares
  the transition path.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): flight deck redirects a guided tab that ends on a question, offer or hand-back"`

---

### Task 15: The brief confirm card (agents with no plan approval)

**Files:**
- Create: `Sources/FlightDeck/Guide/BriefConfirmSheet.swift`
- Modify:
  - `Sources/FlightDeckCLI/CLIArguments.swift`: add the case `.guideConfirmBrief(project: String, wait: Bool)`.
  - `CLIRunner.swift`: dispatch it over the socket.
  - `CLIHelp.swift`: a page for `guide confirm-brief`.
  - the app's control-socket handler, wherever `FleetCommand` is decoded: find it by following the
    `.prompt` case through `FleetService.swift:1950`.
  - `RootView.swift`: present the sheet.
  - `Tests/FlightDeckTests/CLIArgumentsTests.swift`: add the verb to `testEveryVerbHasAPage`.
- Test: `Tests/FlightDeckTests/BriefConfirmTests.swift`, `CLIArgumentsTests`

**Interfaces:**
- Consumes: `Brief.confirm(in:via:now:)` (Task 1).
- Produces:
  ```swift
  // FleetKit
  case guideConfirmBrief(project: String, token: UUID)          // new FleetCommand
  // reply: .ok(confirmed: Bool)
  @MainActor final class BriefConfirmQueue: ObservableObject {
      @Published private(set) var pending: BriefRequest?          // one at a time; later requests queue
      func request(project: URL) async -> Bool                    // true = confirmed (writes via "card"), false = "Keep editing"
      func resolve(confirmed: Bool)
  }
  struct BriefRequest: Identifiable, Equatable { let id: UUID; let project: URL; let markdown: String }
  ```
- **The sheet.** Title "Confirm the direction". The brief is rendered with `AttributedString(markdown:)`.
  Two buttons: "Confirm", and "Keep editing", which returns false and writes nothing.
- `--wait` blocks until resolved. Exit 0 when confirmed, 1 when "Keep editing", 3 when there is no brief.
- Before the app is running a new FleetCommand, an older app drops the socket: the CLI then exits 69,
  and `fd-guide brief request-confirm` relays it. That is acceptable, because the app and CLI ship
  together.

- [ ] **Step 1: Write the failing tests**
  - `testConfirmingWritesACardConfirmation`: `request()` then `resolve(true)` gives
    `Brief.state(...)` `.confirmed` with `via == "card"`.
  - `testKeepEditingWritesNothing`
  - `testASecondRequestWaitsForTheFirst`
  - `testParsesGuideConfirmBrief` in `CLIArgumentsTests`
- [ ] **Step 2: Run them and confirm they fail**: `FD_TEST_FILTER=BriefConfirmTests,CLIArgumentsTests ./scripts/test-unit.sh`.
- [ ] **Step 3: Write the code.**
- [ ] **Step 4: Run them and confirm they pass.** Same filter, plus `./scripts/test-menu-bar.sh`.
- [ ] **Step 5: Commit**: `git commit -m "feat(guide): agents without plan approval confirm the brief through a flight deck card"`

---

### Task 16: Docs and the full gate

**Files:**
- Modify:
  - `docs/ARCHITECTURE.md`: a new section "Guided mode", covering GuideKit, `fd-guide`, the guide
    pack and its delivery per agent, permission profiles, `GuideGate`, and the brief and confirmation
    files.
  - `docs/ARCHITECTURE.md` "Agent skills and the session-start orientation": a row explaining that the
    guide pack is separate and gated on `FD_GUIDED`.
  - `docs/HANDOFF.md`: a top banner for Plan 1, linking spec and plan, and naming Plans 2–6 as next.
  - `docs/FOLLOWUPS.md`, a "Guided mode foundation" section with these entries:
    - the follow-up line is not yet dimmed in the timeline or on the phone (spec §6: a dimmed system
      line); the `followUpPrefix` is the marker a renderer can key on
    - `raisedNeedThisTurn` is always false until `flightdeck need` (Plan 2)
    - any agent Task 13 left without native hooks
  - `AGENTS.md`: Layout rows for `Resources/GuidePlugin/`, `Sources/FDGuide/` and `Sources/FlightDeck/Guide/`.
  - the spec: "Status: approved 2026-12-14; Plan 1 built", and every `guide:<x>` changed to `guide-<x>`.

- [ ] **Step 1: Write the docs.**
- [ ] **Step 2: Run the full gate.** Run `./scripts/test-unit.sh`, which runs the logic lane, including
  GuideKit, here and then the app-hosted suite on the UI-test Mac. Expected: every lane is green, and
  GuideKit's count appears in the logic lane output. Then run `./scripts/test-menu-bar.sh` and expect a pass.
- [ ] **Step 3: Run one smoke run on the UI-test Mac.** Run `./scripts/smoke.sh` once and expect it to
  end with `SMOKE PASS`. This proves that the first-run sheet never shows under
  `-FlightDeckResetState YES`. Do not loop it.
- [ ] **Step 4: Commit**: `git add docs AGENTS.md && git commit -m "docs(guide): guided mode foundation in architecture, handoff and follow-ups"`

---

## Verification (end to end)

1. **The logic lane:** `./scripts/test-logic.sh` is green, and GuideKit is listed.
2. **The full gate:** `./scripts/test-unit.sh` is green, and `./scripts/smoke.sh` ends with `SMOKE PASS` (once).
3. **The binary:** the Task 5 Step 5 smoke test against the Debug bundle's `fd-guide`.
4. **The real app**, after a release swap through the closeout ritual (never a DerivedData launch):
   - In Settings → Agents, set Guided mode to "No".
   - Open a claude tab in a scratch project. `claude` loads `fd:guide-start`, and `/hooks` lists the
     guide hooks.
   - Have it write a brief, and approve it.
   - Ask "should we use Postgres?" in a way that invites a question back. The reply decides and logs
     to `.guide/decisions.md`, and does not end on a question.
   - Repeat in a codex tab. The redirect arrives as a `Flight Deck guide: …` follow-up when native
     hooks are absent.
