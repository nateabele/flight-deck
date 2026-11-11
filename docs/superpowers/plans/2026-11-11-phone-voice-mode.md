# Phone Voice Mode Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Voice mode on the Flight Deck phone app. The phone announces sessions that need you, reads replies aloud and takes spoken commands, answers and prompts for the session in focus. Turns you speak get agent-written spoken replies.

**Architecture:** Four layers.
- **Pure logic in FleetKit**, unit-tested on macOS: `SpokenText`, `VoiceGrammar`, `Announcer`, `VoiceTurnTracker`, `VoiceLines` and `VoiceTurnMarker`.
- **The wire:** an optional `voice` flag on three existing `FleetCommand` cases.
- **The Mac:** it writes a one-shot marker file when a voice turn starts. A new plugin hook (`voice-turn.sh` → `flightdeck voice-turn`) turns that marker into "you are on a voice call" context for that one turn.
- **The phone:** a `Voice/` folder with the audio session, the speech queue, on-device recognisers, a command layer and a voice bar UI.

**Tech Stack:**
- Swift and SwiftUI on iOS 17+.
- AVFoundation: `AVAudioSession`, `AVSpeechSynthesizer`, `AVAudioEngine`.
- Speech: `SFSpeechRecognizer`, plus `SpeechAnalyzer` on iOS 26.
- MediaPlayer: `MPRemoteCommandCenter`.
- XCTest, shell plugin scripts, and the `flightdeck` CLI.

**Spec:** `docs/superpowers/specs/2026-11-11-phone-voice-mode-design.md` (approved 2026-11-11). Section refs (§) below point there.

## Global Constraints

- The iOS deployment target stays `"17.0"`. The iOS 26 recogniser goes behind `if #available(iOS 26, *)`.
- `Info.plist` is generated: edit `project.yml`'s FlightDeckMobile `info: properties:` (beside `NSCameraUsageDescription`), never the gitignored plist. Add `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription`. **No `UIBackgroundModes`.**
- The wire change is additive. `voice` is decoded with `decodeIfPresent(Bool.self, forKey: .voice) ?? false` and **encoded only when true**, so old bytes stay identical. No new `FleetCommand` cases.
- Words a person reads or hears: "agent", never "seat"; "tasks", never "beads"; "Flight Control", never "Flywheel". No invented numbers.
- Recognition is on-device only (`requiresOnDeviceRecognition = true`). Audio never leaves the phone.
- One speaker: every sound on the phone goes through one `SpeechQueue`.
- Numbers pinned by the spec:
  - follow-up window default 5 s (choices off/3/5/8)
  - endpoint silence 0.8 s
  - undo 2 s
  - readback wait 8 s
  - coalescing window 2 s
  - flood cap 6 announcements per rolling 60 s
  - prompt marker skipped if the prompt queued > 60 s
  - brief cut: 2 sentences or 40 words
  - read-more chunk 40 words
  - short title: first 4 words
  - no-match retries: 2
- Test commands:
  - FleetKit: `FD_TEST_FILTER=<Class> ./scripts/test-logic.sh`
  - Mac app-hosted: `FD_TEST_FILTER=<Class> ./scripts/test-unit.sh`
  - Phone: `FD_IOS_ONLY=<Class> ./scripts/test-ios.sh`

## Review Focus

1. **Reconnect or first snapshot.** The first snapshot after connecting, and after any reconnect, is a baseline and announces nothing. A reconnect must not read every waiting session aloud. Test: Task 7, `testFirstSnapshotAfterConnectIsSilent`.
2. **The prompt moves on while undo or readback is pending.** If the target's `openPromptCall` or plan gate changes during the 2 s undo or the 8 s readback, the pending command is dropped and "That question moved on" is spoken. It is never sent against the new prompt. Test: Task 10, `testPendingAnswerDroppedWhenPromptChanges`.
3. **The target tab closes.** If the target session leaves the snapshot, the target clears and the voice bar shows "No session". Commands that need a target say "No session in focus." Test: Task 9, `testTargetClearedWhenSessionDisappears`, and Task 10, `testTargetlessCommandSaysNoSession`.
4. **Odd titles.** An empty, whitespace-only or emoji-only title speaks as "A session". A title of more than four words is cut to four. Test: Task 5, `testShortTitleFallbacks`.
5. **A Mac restart types a queued token twice** (`requeuePromptsLostInRestart`). The marker write is idempotent per token, so one typing gives one conditioned turn and a retype rewrites the same marker. Test: Task 4, `testRetypedVoicePromptWritesOneMarker`.

---

### Task 1: Wire — `voice` flag on prompt, answer and plan resolve

**Files:**
- Modify: `Sources/FleetKit/Frames.swift`:
  - `FleetCommand` cases :243, :273-274 and :287
  - CodingKeys :421-431
  - encode :515-544
  - decode :728-757
- Modify every match site listed by the recon. Positional patterns break:
  - `Sources/FlightDeck/Fleet/FleetService.swift` :812, :1711, :1826, :1847
  - `Sources/FlightDeck/Fleet/ControlScope.swift` :103-109
  - `Sources/FlightDeckCLI/CLIRunner.swift` :270, :305, :503, :662
  - `Sources/FlightDeckMobile/SessionTimelineModel.swift` :849, :1376
  - `Sources/FlightDeckMobile/PlanReviewModel.swift` :68
  - the tests that use positional patterns: `PromptCommandCodingTests`, `ControlScopeTests`, `CLIRunnerTests`, `SessionTimelineBlockedTests`, `SessionTimelinePromptTests`, `PlanReviewModelTests`
- Test: `Tests/FleetKitTests/PromptCommandCodingTests.swift`, `AnswerFrameCodingTests.swift`, `PlanFrameCodingTests.swift`

**Interfaces:**
- Produces:
  - `case prompt(id: UUID, token: UUID, text: String, voice: Bool = false)`
  - `case answerPrompt(id: UUID, token: UUID, call: String, answer: PromptAnswer, agent: String? = nil, voice: Bool = false)`
  - `case resolvePlan(id: UUID, token: UUID, call: String, approve: Bool, feedback: String?, voice: Bool = false)`
  - `CodingKeys.voice` (JSON key `"voice"`)

- [ ] **Step 1: Write failing tests**, one per case:
  - `testVoicePromptRoundTrips`: encode `.prompt(id:token:text:"hi", voice: true)`. The JSON has `"voice":true`, and decoding gives `voice == true`.
  - `testPromptWithoutVoiceKeyDecodesFalse`: an existing fixture JSON with no `voice` key decodes with `voice == false`.
  - `testNonVoicePromptEncodesNoVoiceKey`: the encoded JSON of `voice: false` does not contain `"voice"`.
  - The same three for `answerPrompt` (with `.allow`, and with `.answers`, to prove no key collision with `PromptAnswer`'s keys) and for `resolvePlan`.
- [ ] **Step 2:** `FD_TEST_FILTER=PromptCommandCodingTests,AnswerFrameCodingTests,PlanFrameCodingTests ./scripts/test-logic.sh`. Expect FAIL to compile (no `voice:` label).
- [ ] **Step 3:** Add the associated values, the key, `encodeIfPresent`-style encode (only when true) and `decodeIfPresent ?? false` decode. Fix every match site:
  - Patterns that ignore the flag get `_`.
  - `FleetService` binds `voice` and passes it on in Task 4. For now, bind it as `_`.
  - The CLI sends `voice: false`.
- [ ] **Step 4:** Run the Step 2 command, then `./scripts/test-logic.sh`, `FD_TEST_FILTER=ControlScopeTests,CLIRunnerTests ./scripts/test-unit.sh` and `FD_IOS_ONLY=SessionTimelineBlockedTests,SessionTimelinePromptTests,PlanReviewModelTests ./scripts/test-ios.sh`. Expect all PASS.
- [ ] **Step 5:** Commit: `feat(wire): optional voice flag on prompt, answer and plan resolve`

### Task 2: FleetKit — `VoiceTurnMarker`

**Files:**
- Create: `Sources/FleetKit/VoiceTurnMarker.swift`
- Test: `Tests/FleetKitTests/VoiceTurnMarkerTests.swift`

**Interfaces:**
- Produces:
```swift
public struct VoiceTurnMarker: Codable, Equatable, Sendable {
    public enum Event: String, Codable, Sendable { case userPromptSubmit = "UserPromptSubmit", postToolUse = "PostToolUse" }
    public var event: Event
    public var toolUseID: String?      // required when event == .postToolUse
    public var token: UUID             // the phone's idempotency token
    public var writtenAt: Date
}
public enum VoiceTurnMarkers {
    /// `<eventDir>/voice-turns/<TAB-UUID-uppercase>.json`
    public static func url(tab: UUID, eventDirectory: URL) -> URL
    /// Atomic write; overwrites (idempotent per token).
    @discardableResult public static func write(_ m: VoiceTurnMarker, tab: UUID, eventDirectory: URL) -> Bool
    /// Hook side. Returns true when context should be printed for this event.
    /// - matching event (and toolUseID for PostToolUse): delete, return true
    /// - event == "Stop", or "UserPromptSubmit" against a PostToolUse marker: delete, return false
    /// - anything else: keep, return false. Never throws.
    public static func consume(hookEvent: String, toolUseID: String?, tab: String, eventDirectory: URL) -> Bool
}
```

- [ ] **Step 1: Write failing tests** (temp dir per test):
  - `testUserPromptMarkerConsumedOnceOnUserPromptSubmit`: the first `consume("UserPromptSubmit", nil, …)` is true and the second is false.
  - `testPostToolUseMarkerNeedsMatchingCallID`: `consume("PostToolUse", "toolu_other")` is false and the marker stays; `consume("PostToolUse", "toolu_A")` is true.
  - `testStopDiscardsPostToolUseMarker`: `consume("Stop")` is false and the file is gone.
  - `testUserPromptSubmitDiscardsStalePostToolUseMarker`: it returns false and the file is gone.
  - `testMissingDirectoryOrMarkerReturnsFalse`
  - `testTabMatchingIsCaseInsensitive`: write with a UUID, then consume with the lowercased string.
- [ ] **Step 2:** `FD_TEST_FILTER=VoiceTurnMarkerTests ./scripts/test-logic.sh`. Expect FAIL (no type).
- [ ] **Step 3:** Implement with `JSONEncoder` (`.iso8601` dates) and an atomic `Data.write`. Swallow all errors.
- [ ] **Step 4:** Run the Step 2 command. Expect PASS.
- [ ] **Step 5:** Commit: `feat(fleetkit): one-shot voice turn marker`

### Task 3: Plugin hook — `voice-turn.sh`, `flightdeck voice-turn`, voice text

**Files:**
- Modify: `Sources/FlightDeckTool/main.swift` (an early `if` beside `hook-record` at :20)
- Create: `Resources/ClaudePlugin/scripts/voice-turn.sh` (executable)
- Create: `Resources/ClaudePlugin/context/voice-turn.md`
- Modify: `Resources/ClaudePlugin/hooks/hooks.json`: add `"\"${CLAUDE_PLUGIN_ROOT}/scripts/voice-turn.sh\""` after `record.sh` on `UserPromptSubmit`, `PostToolUse` and `Stop`. Update the manifest's `description` to name it.
- Modify: `Tests/FlightDeckTests/ClaudePluginPayloadTests.swift`: `testEveryHookCommandSurvivesAPluginPathWithASpace` (:168) and, if it asserts commands, `testHooksManifestLoadsOnlyTheEntryModuleAndTheStatusLineShips` (:288)
- Test: new `Tests/FlightDeckTests/VoiceTurnHookTests.swift`

**Interfaces:**
- Consumes: `VoiceTurnMarkers.consume` (Task 2).
- Produces:
  - The CLI verb `flightdeck voice-turn --text-file <path>`. It reads the hook JSON from stdin and the tab from env `FLIGHT_DECK_SESSION_ID`.
  - It prints only when `consume` returns true:
    - for `UserPromptSubmit`, the file's text verbatim;
    - for `PostToolUse`, `{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":<text>}}`.
  - It always exits 0.
- `voice-turn.sh` follows `record.sh`'s contract: `[ -n "${FLIGHT_DECK_EVENT_DIR:-}" ] || exit 0`, `here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 0`, then `if [ -x "${FLIGHTDECK_CLI:-}" ]; then "$FLIGHTDECK_CLI" voice-turn --text-file "$here/../context/voice-turn.md" 2>/dev/null; else cat >/dev/null; fi; exit 0`. Unlike record.sh, its stdout is not redirected.

- [ ] **Step 1: Prove `PostToolUse` context reaches the model (spec §5.3) before building on it.**
  - In the scratchpad, write a settings file with a `PostToolUse` hook that prints `{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"End your reply with the word PINEAPPLE."}}`.
  - Run `claude -p --settings <file> "Run the Bash command 'echo hi', then tell me what it printed."`.
  - Expect the reply to end in PINEAPPLE. Record the outcome in the commit message.
  - If it fails, keep the `PostToolUse` path (it is harmless) and note in `docs/FOLLOWUPS.md` that answer-started turns are unconditioned.
- [ ] **Step 2: Write `voice-turn.md`.** Adapt `~/.claude/skills/voice-mode/hooks/voice-context.sh`'s heredoc, keeping its bullets on: voice call; one to three short sentences then stop; lead with the answer; no markdown or code read aloud; long detail goes to a file plus one sentence; when in doubt say less. Change three things:
  - Drop the `say` progress bullet.
  - Replace "never use click menus" with: "If you need a decision, AskUserQuestion is fine: at most four options, each a short label that is easy to say."
  - Open with `[VOICE TURN — this turn only]`.
- [ ] **Step 3: Write failing tests** in `VoiceTurnHookTests`. Model them on `testRecorderIsSilentWithoutTheEnvironmentVariable` (:49) and `testAnOlderOrMissingCLINeverFailsTheHook` (:135), and run the script from a path with a space:
  - `testPrintsTextOnceForUserPromptSubmit`: plant a marker, then pipe `{"hook_event_name":"UserPromptSubmit"}`. The first run prints the file text and the second prints nothing.
  - `testPrintsAdditionalContextJSONForMatchingPostToolUse`
  - `testSilentWithoutEventDirOrSessionID`
  - `testOlderCLIExitingTwoStillExitsZeroAndPrintsNothing`
  - Update the payload test's counts: 7 recorders, 1 orientation, 3 voice-turn commands, and nothing else.
- [ ] **Step 4:** `FD_TEST_FILTER=VoiceTurnHookTests,ClaudePluginPayloadTests ./scripts/test-unit.sh`. Expect FAIL.
- [ ] **Step 5:** Implement the CLI branch (parse with `JSONSerialization`: `hook_event_name`, `tool_use_id`), the script and the manifest.
- [ ] **Step 6:** Run the Step 4 command. Expect PASS.
- [ ] **Step 7:** Commit: `feat(plugin): voice-turn hook conditions one spoken turn`

### Task 4: Mac — write markers when voice turns start

**Files:**
- Modify: `Sources/FlightDeck/SessionStore.swift`:
  - `QueuedPrompt` :8291 gains `let voice: Bool` and `let enqueuedAt: Date`
  - `submitPrompt` :8401 gains `voice: Bool = false`
  - `flushPromptQueue(_:)`'s `onSent` :8599-8612
- Modify: `Sources/FlightDeck/Fleet/PromptService.swift`: `answer(...)` :162 gains `voice: Bool`. Write the marker after success (:235-242).
- Modify: `Sources/FlightDeck/Fleet/PlanGateService.swift`: `resolve(...)` :293 gains `voice: Bool`. Write the marker on approve success (:326-331), including `resolveGrok`.
- Modify: `Sources/FlightDeck/Fleet/FleetService.swift` :812, :1711, :1826: pass `voice` through.
- Create: `Sources/FlightDeck/Fleet/VoiceTurnWriter.swift`
- Test: `Tests/FlightDeckTests/VoiceTurnMarkerLoopbackTests.swift`, modelled on `PhonePromptLoopbackTests` and `AnswerLoopbackTests`

**Interfaces:**
- Consumes: `VoiceTurnMarkers.write` (Task 2), `ClaudePluginLocation.eventDirectory`.
- Produces: `@MainActor final class VoiceTurnWriter { init(eventDirectory: URL = ClaudePluginLocation.eventDirectory, now: @escaping () -> Date = Date.init); func promptTyped(tab: UUID, token: UUID, enqueuedAt: Date); func answered(tab: UUID, call: String, token: UUID) }`.
  - `promptTyped` writes `.userPromptSubmit` only if `now() - enqueuedAt <= 60`.
  - `answered` writes `.postToolUse` with `toolUseID: call`.
  - `SessionStore`, `PromptService` and `PlanGateService` each take a `VoiceTurnWriter` (defaulted) so tests inject a temp dir and clock.

- [ ] **Step 1: Write failing tests:**
  - `testVoicePromptMarkerWrittenAtTypingNotAcceptance`: the agent is busy, so the prompt queues and no file exists. When the queue flushes, the file exists with event `UserPromptSubmit`.
  - `testVoicePromptQueuedOverSixtySecondsWritesNoMarker`
  - `testNonVoicePromptWritesNoMarker`
  - `testRetypedVoicePromptWritesOneMarker` (Review Focus 5)
  - `testVoiceAllowWritesPostToolUseMarkerWithCallID`
  - `testVoiceDenyWritesNoMarker`
  - `testRefusedAnswerPromptChangedWritesNoMarker`
  - `testVoicePlanApproveWritesMarker`
  - `testVoicePlanSendBackWritesNoMarker`
- [ ] **Step 2:** `FD_TEST_FILTER=VoiceTurnMarkerLoopbackTests ./scripts/test-unit.sh`. Expect FAIL.
- [ ] **Step 3:** Implement:
  - `enqueuedAt` is set in `submitPrompt`. A restart requeue keeps the original value.
  - A deny (`.deny`) or a send-back (`approve == false`) never writes a marker.
- [ ] **Step 4:** Run the Step 2 command, then `FD_TEST_FILTER=PhonePromptLoopbackTests,AnswerLoopbackTests,FleetServiceTests ./scripts/test-unit.sh`. Expect PASS.
- [ ] **Step 5:** Commit: `feat(mac): mark voice turns for the voice-turn hook`

### Task 5: FleetKit — `SpokenText`

**Files:**
- Create: `Sources/FleetKit/Voice/SpokenText.swift`
- Test: `Tests/FleetKitTests/SpokenTextTests.swift`

**Interfaces:**
- Produces:
```swift
public enum SpokenText {
    public static func clean(_ markdown: String) -> String
    public static func brief(_ cleaned: String) -> (text: String, truncated: Bool)   // 2 sentences or 40 words
    public static func chunks(_ cleaned: String) -> [String]                         // ~40 words, split at sentence ends when possible
    public static func shortTitle(_ title: String) -> String                         // first 4 words; "A session" fallback
    public static func lastReply(in items: [TimelineItem]) -> String?                // joined .assistantText bodies after the last .userTurn
    public static func planTitle(_ plan: String?) -> String                          // first markdown heading text, else "a plan"
}
```

- [ ] **Step 1: Write failing tests**, one assertion per rule in §6.3:
  - `testDropsFencedCode`
  - `testInlineCodeBecomesItsWords`: "`git push`" becomes "git push".
  - `testStripsEmphasisHeadersBulletsPipes`
  - `testLinksBecomeTheirText`
  - `testPathsShortenToLastTwoComponents`: "/Users/me/Projects/x/Sources/Foo.swift" becomes "Sources/Foo.swift".
  - `testHexIdsSpokenGenerically`: "9af543c03" becomes "a commit", and a UUID becomes "an id".
  - `testFlattensWhitespace`
  - `testBriefCutsAtTwoSentences`, `testBriefCutsAtFortyWords`, `testBriefReportsNotTruncatedForShortText`
  - `testShortTitleFallbacks` (Review Focus 4)
  - `testLastReplyTakesTextAfterLastUserTurn`, `testLastReplyNilWhenOnlyToolCalls`
  - `testPlanTitleFromFirstHeading`
  - Fixtures: two real assistant messages copied from a transcript in this repo's sessions, with paths scrubbed.
- [ ] **Step 2:** `FD_TEST_FILTER=SpokenTextTests ./scripts/test-logic.sh`. Expect FAIL.
- [ ] **Step 3:** Implement with `Regex` or `NSRegularExpression`, applying the passes in the order they are listed in §6.3.
- [ ] **Step 4:** Run the Step 2 command. Expect PASS.
- [ ] **Step 5:** Commit: `feat(fleetkit): SpokenText cleaner for voice`

### Task 6: FleetKit — `VoiceGrammar`

**Files:**
- Create: `Sources/FleetKit/Voice/VoiceGrammar.swift`
- Test: `Tests/FleetKitTests/VoiceGrammarTests.swift`

**Interfaces:**
- Consumes: `OpenPrompt`, `PromptQuestion`, `WirePlanGate`.
- Produces:
```swift
public struct VoiceContext: Equatable, Sendable {
    public var prompt: OpenPrompt?          // target's open prompt
    public var questionIndex: Int           // which question of a .question form is being asked
    public var planGate: WirePlanGate?
    public var acceptsTypedAnswers: Bool    // WireSession.acceptsTypedAnswers
    public var awaitingReadback: Bool
    public var hasTarget: Bool
}
public enum VoiceIntent: Equatable, Sendable {
    case stop, voiceOff, sayAgain, status, next, readIt, readMore, openIt
    case allow, deny
    case select([Int])              // zero-based option indices into questions[questionIndex].options
    case other(String)              // "something else: …"
    case approvePlan, sendBack(String)
    case interrupt, confirm
    case prompt(String)
    case noMatch
}
public enum VoiceGrammar { public static func parse(_ utterance: String, in context: VoiceContext) -> VoiceIntent }
```
- Precedence:
  1. Global words (stop, quiet, voice off, say again, who's waiting, status, next, read it, read more, more, open it) always win.
  2. If `awaitingReadback`, only "confirm" gives `.confirm`; everything else is `.noMatch`. "yes" and "roger" are not accepted.
  3. Permission: allow/yes/approve gives `.allow`; deny/no gives `.deny`.
  4. Question: numbers ("one"…"nine", digits, "first"…"ninth", "option two"), lists ("one and three", "one, three"; multi-select only), a unique label match (normalized, edit distance ≤ max(1, label.count/5)), and "something else[:,] X" only when `allowsOther && acceptsTypedAnswers`.
  5. Plan gate: approve gives `.approvePlan`; "send back[,:] X" gives `.sendBack(X)`.
  6. interrupt / cancel that.
  7. Otherwise: `.noMatch` if a prompt or plan gate is open, `.prompt(original text)` if not, and `.noMatch` if there is no target.

- [ ] **Step 1: Write failing tests.** One per §4.6 row, plus:
  - `testAmbiguousLabelIsNoMatch`
  - `testListOnSingleSelectIsNoMatch`
  - `testOutOfRangeNumberIsNoMatch`
  - `testSomethingElseOnlyWhenSupported`
  - `testYesIsNotAReadback`
  - `testFreeTextWithOpenQuestionIsNoMatchNotPrompt`
  - `testFreeTextWithNoPromptIsPrompt`
  - `testGlobalStopWinsDuringReadback`
- [ ] **Step 2:** `FD_TEST_FILTER=VoiceGrammarTests ./scripts/test-logic.sh`. Expect FAIL.
- [ ] **Step 3:** Implement as a pure function with no state.
- [ ] **Step 4:** Run the Step 2 command. Expect PASS.
- [ ] **Step 5:** Commit: `feat(fleetkit): voice command grammar`

### Task 7: FleetKit — `Announcer`, `VoiceTurnTracker`, `VoiceLines`

**Files:**
- Create: `Sources/FleetKit/Voice/Announcer.swift`, `VoiceTurnTracker.swift`, `VoiceLines.swift`
- Test: `Tests/FleetKitTests/AnnouncerTests.swift`, `VoiceTurnTrackerTests.swift`, `VoiceLinesTests.swift`

**Interfaces:**
- Consumes: `WireSession` (`activity`, `waitingFor`, `answerless`, `apiError`, `openPromptCall`, `title`, `agent`), `SpokenText.shortTitle`.
- Produces:
```swift
public enum Earcon: Sendable { case needsYou, failed, done, listenStart, listenEnd }
public enum Announcement: Equatable, Sendable {
    case needsYou([UUID])                 // tier 1, coalesced, in arrival order
    case stopped(UUID, label: String)     // tier 2
    case voiceReply(UUID)                 // tier 3 — phone fetches the reply text
    case finished([UUID])                 // tier 4, coalesced
    public var tier: Int { get }
    public var earcon: Earcon? { get }
}
public struct Announcer: Sendable {
    public init(announceFinished: Bool = true)
    /// nil `previous` = baseline (first snapshot / after reconnect): returns [].
    public mutating func ingest(previous: [WireSession]?, next: [WireSession], voiceTurns: Set<UUID>, now: Date) -> [Announcement]  // tier 2/3 immediate
    public mutating func flush(now: Date) -> [Announcement]   // releases tier 1/4 batches whose 2 s window has elapsed
    public private(set) var droppedFinishedCount: Int          // flood-cap overflow, cleared by takeDropped()
    public mutating func takeDropped() -> Int
}
public struct VoiceTurnTracker: Sendable {
    public mutating func sent(token: UUID, session: UUID, at: Date)      // spoken prompt sent
    public mutating func typed(token: UUID, at: Date) -> UUID?           // promptTyped: begins the turn if ≤ 60 s
    public mutating func answered(session: UUID)                         // spoken allow/answer acked: begins the turn
    public mutating func nonVoicePromptTyped(session: UUID)              // ends it
    public mutating func sessionWentIdle(_ session: UUID) -> Bool        // ends it; true if it was a voice turn
    public var active: Set<UUID> { get }
}
public enum VoiceLines {   // exact copy from spec §4.2, §4.4, §4.6, §4.7
    public static func needsYou(_ titles: [String]) -> String        // "Seed needs you." / "Two sessions need you."
    public static func stopped(_ title: String, label: String) -> String  // "Seed stopped: " + label up to " · ", cleaned
    public static func finished(_ titles: [String]) -> String         // "Seed finished." / "Three sessions finished."
    public static func permission(_ title: String, tool: String?, summary: String?) -> String
    public static func question(_ q: PromptQuestion, offerOther: Bool) -> String
    public static func planReady(_ title: String, planTitle: String) -> String
    public static func status(waiting: [String], stopped: Int, working: Int, droppedFinished: Int) -> String
    public static let sent, denied, sentBack, movedOn, lostMac, notConnected, noSession, useScreen, waitingNotWorking: String
    public static func readback(_ action: String, title: String) -> String   // "Approve the plan for Seed. Say confirm."
    public static func retry(optionCount: Int) -> String                     // "Say a number, one to three."
}
```
- Tier rules:
  - Tier 1 fires when `activity` becomes `"waiting"` and `!answerless`, or when `openPromptCall` changes while waiting.
  - Tier 2 fires when `apiError` goes from nil to non-nil.
  - The transition `busy` → `idle` is tier 3 if the session is in `voiceTurns`, else tier 4.
  - Flood cap: at most 6 announcements emitted per rolling 60 s. Tier-4 overflow is dropped and counted; tiers 1–3 are never dropped.
  - `announceFinished == false` suppresses tier 4 entirely.

- [ ] **Step 1: Write failing tests:**
  - `testFirstSnapshotAfterConnectIsSilent` (Review Focus 1)
  - `testWaitingWithPromptIsTierOne`, `testAnswerlessWaitingIsSilent`
  - `testSupersededPromptWhileWaitingReannounces`
  - `testApiErrorIsTierTwo`
  - `testVoiceTurnIdleIsVoiceReply`, `testOtherIdleIsFinished`
  - `testFinishedWithinTwoSecondsCoalesce`, `testNeedsYouWithinTwoSecondsCoalesce`
  - `testFloodCapDropsOnlyFinished`, `testAnnounceFinishedOffSuppressesTierFour`
  - `testProgressAndSubagentChangesAreSilent`
  - The tracker:
    - `testTypedWithinSixtySecondsBeginsTurn`
    - `testTypedAfterSixtySecondsDoesNotBeginTurn`
    - `testNonVoicePromptEndsTurn`
    - `testIdleEndsTurnAndReportsIt`
  - `VoiceLines`: one exact-string test per function.
- [ ] **Step 2:** `FD_TEST_FILTER=AnnouncerTests,VoiceTurnTrackerTests,VoiceLinesTests ./scripts/test-logic.sh`. Expect FAIL.
- [ ] **Step 3:** Implement with no clocks inside: every method takes `now`.
- [ ] **Step 4:** Run the Step 2 command. Expect PASS.
- [ ] **Step 5:** Commit: `feat(fleetkit): voice announcer, turn tracker and lines`

### Task 8: Phone — FleetModel seams and settings

**Files:**
- Modify: `Sources/FlightDeckMobile/FleetModel.swift`:
  - the `onEvent` switch at :1040-1043
  - the place it assigns its session list from a snapshot or event
  - near `sendPrompt` :800
- Create: `Sources/FlightDeckMobile/Voice/VoiceSettings.swift`
- Test: `Tests/FlightDeckMobileTests/FleetModelVoiceSeamTests.swift`, `VoiceSettingsTests.swift`

**Interfaces:**
- Produces, on `FleetModel`:
  - `var onPromptTyped: ((_ session: UUID, _ token: UUID) -> Void)?`, called for every `.promptTyped`, including tabs with no timeline model.
  - `var onSessionsChanged: ((_ previous: [WireSession]?, _ next: [WireSession]) -> Void)?`. It gets `previous == nil` for the first snapshot after any (re)connect.
  - `func interrupt(_ id: UUID, then completion: @escaping (Result<Void, FleetRequestError>) -> Void)`, which sends `.interruptSession(id:)` through `connector.send`.
- Produces: `@Observable final class VoiceSettings { init(defaults: UserDefaults = .standard); var voiceIdentifier: String?; var rate: Float /* AVSpeechUtteranceDefaultSpeechRate */; var followUpSeconds: Int /* 0,3,5,8; default 5 */; var announceFinished: Bool /* true */; var earcons: Bool /* true */ }`. Keys are prefixed `voice.`, following `AnswerDraftStore`'s direct-`UserDefaults` pattern.

- [ ] **Step 1: Write failing tests:**
  - `testPromptTypedReachesVoiceHookWithoutTimelineModel`
  - `testSessionsChangedGivesNilPreviousAfterReconnect`
  - `testInterruptSendsInterruptSession`, using the connector test double the existing FleetModel tests use
  - `testSettingsDefaults`, `testSettingsPersist`
- [ ] **Step 2:** `FD_IOS_ONLY=FleetModelVoiceSeamTests,VoiceSettingsTests ./scripts/test-ios.sh`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the Step 2 command. Expect PASS.
- [ ] **Step 5:** Commit: `feat(phone): voice seams on FleetModel and voice settings`

### Task 9: Phone — audio: `VoiceSession`, `SpeechQueue`, earcons, `SFSpeechRecognizer` listener

**Files:**
- Create: `Sources/FlightDeckMobile/Voice/VoiceAudio.swift` (audio session + earcon synthesis)
- Create: `Sources/FlightDeckMobile/Voice/SpeechQueue.swift`
- Create: `Sources/FlightDeckMobile/Voice/SpeechListener.swift` (protocol + `SFSpeechListener`)
- Create: `Sources/FlightDeckMobile/Voice/VoiceSession.swift`
- Modify: `project.yml`, adding the two usage strings
- Modify: `Sources/FlightDeckMobile/FlightDeckMobileApp.swift`: own a `VoiceSession`, end it in the existing `.onChange(of: scenePhase)` when the phase is not `.active`
- Test: `Tests/FlightDeckMobileTests/SpeechQueueTests.swift`, `VoiceSessionTests.swift`

**Interfaces:**
- Consumes: `Announcement`, `Earcon`, `VoiceLines` (Task 7); `VoiceSettings`, the `FleetModel` seams (Task 8).
- Produces:
```swift
@MainActor protocol Speaker: AnyObject { func speak(_ text: String, done: @escaping () -> Void); func stopNow(); func play(_ e: Earcon) }
@MainActor final class SpeechQueue {
    init(speaker: Speaker, settings: VoiceSettings)
    func enqueue(_ line: String, tier: Int, earcon: Earcon?)   // tier order, then FIFO; never cuts the current line
    func cut()                                                 // press: stop now + clear queue
    func sayAgain()                                            // replays last line (history of 10)
    var onIdleAfterPrompting: (() -> Void)?                    // fires when a line marked opensFollowUp finishes
    var isSpeaking: Bool { get }
}
@MainActor protocol SpeechListener: AnyObject {
    func start(onPartial: @escaping (String) -> Void) throws
    func finish() -> String     // stop and return final text
    func cancel()
}
@MainActor @Observable final class VoiceSession {
    init(fleet: FleetModel, settings: VoiceSettings, makeListener: @escaping () -> SpeechListener, speaker: Speaker)
    private(set) var isOn: Bool
    private(set) var phase: Phase            // .idle, .listening(partial: String), .speaking(String)
    var focusedSession: UUID?                 // set by SessionTimelineScreen appear/disappear
    private(set) var target: UUID?            // focused ?? last announced/read; cleared when it leaves the snapshot
    var requestedOpen: UUID?                  // "open it" / tap on target chip
    func turnOn() async -> Bool               // permissions; false + visible reason if denied
    func turnOff()
    func pressBegan()                         // cut speech, start listening
    func pressEnded()                         // hold release → finalize
    func tap()                                // start; endpoint after 0.8 s with no new partial
    var onUtterance: ((String) -> Void)?      // VoiceCommander (Task 10) plugs in
}
```
- Audio session: `.playAndRecord`, mode `.voiceChat`, options `[.allowBluetooth (named .allowBluetoothHFP in the iOS 26 SDK), .defaultToSpeaker]`. Activate on `turnOn` and deactivate (`.notifyOthersOnDeactivation`) on `turnOff`.
- `isIdleTimerDisabled` is true while on.
- Headset: `MPRemoteCommandCenter.shared().togglePlayPauseCommand`, `playCommand` and `pauseCommand` each call `tap()`, with `MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "Flight Deck voice"]` while on. Remove the targets on off.
- Earcons are synthesized at runtime: short sine/two-tone buffers under 400 ms, played on an `AVAudioPlayerNode`. This settles §8's "sound design" as builder's call. No asset files.
- The real `Speaker` uses `AVSpeechSynthesizer` with the `VoiceSettings` voice and rate.
- `SFSpeechListener` uses `SFSpeechRecognizer(locale: .current)`, `requiresOnDeviceRecognition = true`, and feeds `SFSpeechAudioBufferRecognitionRequest` from an `AVAudioEngine` input tap.
- The 0.8 s endpoint timer lives in `VoiceSession`, so it is shared by both listeners. A follow-up window opens via `onIdleAfterPrompting` for `followUpSeconds`: `listenStart` earcon, then `listenEnd` with no speech.
- `VoiceSession` wires `fleet.onSessionsChanged` into `Announcer.ingest`. A 0.5 s repeating `flush` timer runs while on. Tier-3 announcements fetch reply text:
  - from `fleet.timelineModels[id]?.feed.items`, or
  - from `fleet.timelinePage(.timeline(session:anchor:.latest, limit: TimelineLimits.defaultLimit))`,
  - then `SpokenText.lastReply` → `clean`, speaking it whole for voice turns (and `brief` for unconditioned ones).

- [ ] **Step 1: Write failing tests** with fake `Speaker` and `SpeechListener`:
  - `testHigherTierPlaysNextButDoesNotCut`
  - `testCutStopsAndClears`
  - `testSayAgainReplaysLast`
  - `testFollowUpOpensAfterPromptLineAndClosesAfterWindow` (inject the timer)
  - `testEndsWhenSceneLeavesActive`
  - `testTapEndpointsAfterSilence`
  - `testHoldFinalizesOnRelease`
  - `testPressWhileSpeakingCutsThenListens`
  - `testTurnOnFailsVisiblyWhenPermissionDenied` (inject the permission check)
  - `testTargetFallsBackToLastAnnounced`
  - `testTargetClearedWhenSessionDisappears` (Review Focus 3)
- [ ] **Step 2:** `FD_IOS_ONLY=SpeechQueueTests,VoiceSessionTests ./scripts/test-ios.sh`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the Step 2 command, then a full `./scripts/test-ios.sh`. Expect PASS.
- [ ] **Step 5:** Commit: `feat(phone): voice audio session, speech queue and listener`

### Task 10: Phone — `VoiceCommander`

**Files:**
- Create: `Sources/FlightDeckMobile/Voice/VoiceCommander.swift`
- Test: `Tests/FlightDeckMobileTests/VoiceCommanderTests.swift`

**Interfaces:**
- Consumes:
  - `VoiceGrammar`, `VoiceIntent`, `VoiceContext`, `VoiceLines`, `VoiceTurnTracker`, `SpokenText`
  - `FleetModel.sendPrompt(_:then:)`, `answerPrompt(_:then:)`, `interrupt(_:then:)`
  - `VoiceSession`, `SpeechQueue`
  - the target's `OpenPrompt`: `SessionTimelineModel.blockedPrompt` when a model exists, else `OpenPrompt.find` over a fetched page
- Produces: `@MainActor @Observable final class VoiceCommander { init(fleet:, session: VoiceSession, queue: SpeechQueue, now: () -> Date, schedule: (TimeInterval, @escaping () -> Void) -> Cancellable); func handle(_ utterance: String); private(set) var pending: Pending? /* .undo(text, deadline) | .readback(action, deadline) */; func undo() }`.
- Behaviour, from §4.6 and §4.7:
  - Prompt, answers and send-back wait out the 2 s undo, then send `voice: true` with a fresh `UUID()` token. Each speaks its two-word ack.
  - Allow and deny send at once. Deny speaks "Denied." and is not a voice turn.
  - Approve and interrupt read back and wait 8 s for `.confirm`.
  - Interrupt on a target that is not `busy` speaks `waitingNotWorking`.
  - A multi-question form walks `questionIndex`, collecting `[[AnswerSelection]]`, then sends one `.answers`.
  - `.noMatch` on an open prompt: retry 1 is `VoiceLines.retry`, retry 2 re-reads the options, then `useScreen`.
  - `.failure(.server(code: "prompt_changed"))` speaks `movedOn`, then re-reads the new prompt.
  - `.failure(.disconnected)` speaks `notConnected`.
  - It calls `VoiceTurnTracker.sent`/`answered` on send and ack.

- [ ] **Step 1: Write failing tests**, one per behaviour above, plus:
  - `testPendingAnswerDroppedWhenPromptChanges` (Review Focus 2)
  - `testTargetlessCommandSaysNoSession` (Review Focus 3)
  - `testUndoCancelsBeforeSend`
  - `testReadbackTimesOutAfterEightSeconds`
  - `testDenyIsNotAVoiceTurn`
  - `testSentPromptCarriesVoiceTrue` (inspect `fleet.sentCommands`)
- [ ] **Step 2:** `FD_IOS_ONLY=VoiceCommanderTests ./scripts/test-ios.sh`. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the Step 2 command. Expect PASS.
- [ ] **Step 5:** Commit: `feat(phone): voice commander`

### Task 11: Phone — voice bar, toggles, settings sheet, focus wiring

**Files:**
- Create: `Sources/FlightDeckMobile/Voice/VoiceBar.swift`, `VoiceSettingsSheet.swift`
- Modify:
  - `Sources/FlightDeckMobile/FleetListScreen.swift` toolbar (:196-222): a mic toggle item, and "Voice settings…" in the More menu
  - `Sources/FlightDeckMobile/SessionTimelineScreen.swift` toolbar (:93-110): a mic toggle. Set `voice.focusedSession` on appear and clear it on disappear.
  - `Sources/FlightDeckMobile/FlightDeckMobileApp.swift`: `.safeAreaInset(edge: .bottom)` with `VoiceBar` while `isOn`, above the composer. Observe `requestedOpen` and push that session using the list's existing navigation.
- Test: `Tests/FlightDeckMobileTests/VoiceBarStateTests.swift` for the bar's pure view state: the target label, transcript, Undo visibility, and "No session"

**Interfaces:**
- Consumes: `VoiceSession`, `VoiceCommander`, `VoiceSettings`, `SpokenText.shortTitle`.

- [ ] **Step 1: Write failing tests** for `VoiceBarState(session:commander:sessions:)`:
  - `testShowsTalkingToShortTitle`
  - `testShowsNoSessionWithoutTarget`
  - `testShowsUndoDuringPendingUndo`
  - `testShowsSayConfirmDuringReadback`
  - `testShowsLivePartial`
- [ ] **Step 2:** `FD_IOS_ONLY=VoiceBarStateTests ./scripts/test-ios.sh`. Expect FAIL.
- [ ] **Step 3:** Implement the state, the views and the wiring:
  - The mic button is a full-width thumb control. Tap and hold share one control, with hold past 0.3 s meaning push-to-talk; this settles §8 as builder's call.
  - The bar follows the mobile spec's colour rules: accent while listening, amber for a pending readback.
  - The settings sheet holds voice (Premium/Enhanced first), rate, follow-up, finished announcements and earcons.
- [ ] **Step 4:** Run the Step 2 command, then a full `./scripts/test-ios.sh`. Expect PASS.
- [ ] **Step 5:** Render the voice bar in its four states (idle, listening, undo, readback) using the offscreen render technique from memory `offscreen-render-technique`. Save the PNGs to the scratchpad, and list their paths in the task report for the maintainer.
- [ ] **Step 6:** Commit: `feat(phone): voice bar, toggles and settings`

### Task 12: Phone — iOS 26 `SpeechAnalyzer` listener

**Files:**
- Modify: `Sources/FlightDeckMobile/Voice/SpeechListener.swift`: add `@available(iOS 26, *) final class AnalyzerListener: SpeechListener` using `SpeechTranscriber` + `SpeechAnalyzer`, fed from the same `AVAudioEngine` tap. Partial results come from volatile results and the final text from finalized results.
- Modify: the `VoiceSession` factory in `FlightDeckMobileApp.swift`: `if #available(iOS 26, *) { AnalyzerListener() } else { SFSpeechListener() }`. Fall back to `SFSpeechListener` if the transcriber's locale assets are not installed and cannot be installed on-device.

- [ ] **Step 1:** Build: `./scripts/test-ios.sh` (the whole suite compiles both paths). Expect PASS.
- [ ] **Step 2:** Commit: `feat(phone): SpeechAnalyzer listener on iOS 26`

### Task 13: On-device verification (needs the maintainer's phone)

Unit tests and the simulator cannot show these (spec §9; memories `ios-keyboard-tracking-lessons`, `deploy-phone-exits-zero-on-failure`).

- [ ] **Step 1:** Build Release in the main checkout after merging: run `xcodegen` first (memory `xcodegen-before-release`). Deploy to the phone with the repo's phone deploy script, then check the installed bundle's mtime, because the deploy exits 0 on failure.
- [ ] **Step 2:** With the maintainer, check each item and record pass or fail:
  - echo cancellation with speaker output: a reply does not trigger the follow-up mic;
  - the headset button with AirPods and with wired EarPods;
  - the recogniser actually used (iOS version);
  - a spoken prompt to a Claude tab gets a 1–3 sentence reply, while a typed one gets a normal reply;
  - a spoken allow gets a conditioned reply, or note that `PostToolUse` context did not apply;
  - leaving the foreground ends voice mode.
- [ ] **Step 3:** Measure 20 tries of release → earcon and end of speech → first ack audio, with timestamps logged as one summary line per try (never per frame). Report the medians against the targets of 100 ms and 800 ms.
- [ ] **Step 4:** Write the results into `docs/FOLLOWUPS.md` (failures) and the commit message. Commit: `docs: phone voice mode on-device results`
