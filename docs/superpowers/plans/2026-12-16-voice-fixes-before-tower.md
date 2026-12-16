# Voice Fixes Before the Tower: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Steps use checkbox (`- [ ]`) syntax. On completion of plan approval, save this file as `docs/superpowers/plans/2026-12-16-voice-fixes-before-tower.md`.

## Context

The approved control tower design has two parts that stand alone and fix things broken today: spoken prompts lost behind a busy agent, and "read it" answering "Nothing to read" with a plan open. This plan is those two.

**The rest comes as two more plans, in this order:**
1. **Tower on the Mac:** actions, confirmation rules, transcript questions, model choice and fallback. It also covers the two short phone tests (talking over the loudspeaker, and locked use).
2. **Tower on the phone:** open mic, "send", summaries, corrections, the expanding bar, and locked use. It depends on the results of those phone tests, so it is written after them.

**Goal:** A spoken prompt reaches a busy agent at once, a prompt that is never delivered is announced, and "read it" reads whatever is open.

**Architecture:** Remove the voice-only hold in the Mac's prompt queue, so a spoken prompt takes the same path as a typed one. On the phone, pass `promptExpired` to voice mode, and make `VoiceCommander.read` look for an open plan, then an open dialog, then the last reply.

**Tech Stack:** Swift, XCTest. FleetKit (macOS and iOS), FlightDeckMobile, FlightDeck.

**Spec:** `docs/superpowers/specs/2026-12-16-voice-control-tower-design.md` (§5.5, §5.8, §7 step 2, §8 "Reading")

## Global Constraints

- No wire changes. `promptExpired` already reaches the phone.
- iOS target stays 17.0. `Sources/FlightDeckMobile` top level stays flat; voice files stay in its existing `Voice/` folder.
- Confirm each new test fails for the right reason before fixing. Never weaken an assertion.
- Comments explain why, and name the failure they prevent. Remove comments that describe the old hold.
- Work in a worktree under `flight-deck-worktrees/`, never `/tmp`. Other sessions share the main checkout: leave its untracked files alone, and never stash.
- Run `./scripts/build-boringssl.sh` in the new worktree before any build.
- Commits: lowercase, behavioral, imperative, with the repository's `Co-Authored-By` trailer.
- Reading order for "read it": open plan, then open question or permission request, then last reply.

## Review Focus

1. **Voice mode is off when a prompt expires.** Expected: it is announced the next time voice turns on. (Task 2)
2. **The plan's text is only in the transcript.** Expected: it is still read. (Task 3)
3. **The plan changes or closes while it is being read.** Expected: "read more" does not continue the old plan. (Task 3)
4. **The fetch fails.** Expected: it says it couldn't get the text, not "Nothing to read." (Task 3)
5. **A dialog is open on a busy tab when a spoken prompt arrives.** Expected: the same as a typed prompt, and never typed into the dialog. (Task 1)

---

### Task 1: A spoken prompt goes to a busy agent at once

**Files:**
- Modify: `Sources/FlightDeck/SessionStore.swift` (`flushPromptQueue(_:)` near 9245–9270; `voiceHoldLogged` near 6812, 8943–8946, 9139)
- Modify: `Sources/FlightDeck/Fleet/VoiceTurnWriter.swift` (comment only, if it describes the hold)
- Test: `Tests/FlightDeckTests/VoiceTurnMarkerLoopbackTests.swift`

**Interfaces:** `submitPrompt(_:token:to:voice:)` keeps its signature. For a busy tab it now returns `.sent` for voice, as it does for typed text.

- [ ] **Step 1: Commit the approved spec and this plan** to the branch: `docs: control tower design and the voice fixes plan`.
- [ ] **Step 2: Run `flightdeck index impact` on `SessionStore.swift`.** The edit guard requires it.
- [ ] **Step 3: Replace the hold tests.** Delete `testVoicePromptToBusyTabIsNotTypedUntilIdle`, `testVoicePromptHeldOverSixtySecondsIsTypedWithoutMarker` and `testHeldVoicePromptIsLoggedOnce`; they assert the behavior being removed. `testVoicePromptQueuedOverSixtySecondsWritesNoMarker` still covers the 60-second rule. Add:

```swift
func testVoicePromptToBusyTabIsTypedAtOnce() throws {
    let (store, spy, session) = makeStore(activity: .busy)
    XCTAssertEqual(store.submitPrompt("ship it", token: UUID(), to: session.id, voice: true), .sent)
    XCTAssertEqual(spy.sent, ["ship it"])
}

/// Entries behind a spoken prompt used to wait with it.
func testTypedPromptBehindAVoicePromptIsNotHeld() throws {
    let (store, spy, session) = makeStore(activity: .busy)
    store.submitPrompt("first", token: UUID(), to: session.id, voice: true)
    store.submitPrompt("second", token: UUID(), to: session.id)
    store.flushPromptQueueForTesting()
    XCTAssertEqual(spy.sent, ["first", "second"])
}

/// The dialog guard is `inject`'s, and it must treat both the same.
func testVoicePromptUnderADialogBehavesAsATypedOne() throws {
    var results: [[String]] = []
    for voice in [true, false] {
        let (store, spy, session) = makeStore(activity: .waiting)
        spy.showOptions(["Yes", "No"], selected: 0)
        store.submitPrompt("ship it", token: UUID(), to: session.id, voice: voice)
        results.append(spy.sent)
    }
    XCTAssertEqual(results, [[], []])
}
```

- [ ] **Step 4: Run and see the first two fail.** `FD_TEST_FILTER=VoiceTurnMarkerLoopbackTests ./scripts/test-unit.sh`. Expected: `.queued` is not `.sent`.
- [ ] **Step 5: Delete the `if head.voice, statuses[id]?.agentActivity != .idle` block**, its comment, and every use of `voiceHoldLogged`. In its place, leave a short comment: spoken prompts are typed mid-turn on purpose. The hold lost them at `phonePromptWindow`. The cost is that a reply may go unconditioned, or be read at the wrong moment, until the tower ships. Leave the marker write in `onSent` unchanged: if the running turn's `Stop` deletes it, the reply is only unconditioned.
- [ ] **Step 6: Run the same filter, plus `PhonePromptDispatchTests` and `RestartRequeueTests`.** Expected: pass.
- [ ] **Step 7: Commit.** `fix(voice): type a spoken prompt into a busy agent instead of holding it until it expires`

### Task 2: Say so when a spoken prompt is never delivered

**Files:**
- Modify: `Sources/FleetKit/Voice/VoiceLines.swift`
- Modify: `Sources/FlightDeckMobile/FleetModel.swift` (near 65 and 1147)
- Modify: `Sources/FlightDeckMobile/Voice/VoiceFleetPort.swift`, `VoiceSession.swift`, `VoiceCommander.swift` (`sendPrompt`)
- Test: `Tests/FleetKitTests/VoiceLinesTests.swift`, `Tests/FlightDeckMobileTests/FleetModelVoiceSeamTests.swift`, `VoiceCommanderTests.swift`; add the hook to `FakeFleetPort` in `VoiceFakes.swift`

**Interfaces:**
- `VoiceLines.neverDelivered(_ title: String, text: String) -> String`
- `VoiceFleetPort.onPromptExpired: ((_ session: UUID, _ token: UUID) -> Void)? { get set }`
- `VoiceSession.noteSpokenPrompt(token: UUID, session: UUID, text: String)`

- [ ] **Step 1: Write the failing tests.**

```swift
// VoiceLinesTests
func testNeverDeliveredNamesTheSessionAndTheWords() {
    XCTAssertEqual(VoiceLines.neverDelivered("Seed", text: "run the tests"),
                   "Seed never got your message: run the tests.")
    let long = (1...20).map { "w\($0)" }.joined(separator: " ")
    XCTAssertEqual(VoiceLines.neverDelivered("Seed", text: long),
                   "Seed never got your message, starting: w1 w2 w3 w4 w5 w6 w7 w8.")
}

// FleetModelVoiceSeamTests: as testPromptTypedReachesVoiceHookWithoutTimelineModel, for
// .promptExpired and onPromptExpired
func testPromptExpiredReachesVoiceHookWithoutTimelineModel() async throws

// VoiceCommanderTests. Each sends "run the tests" through `say` and the undo window, and takes
// the token from `fleet.sentCommands`.
func testExpiredSpokenPromptIsAnnounced()
    // after onPromptExpired: spoken.last == "Seed never got your message: run the tests."
func testExpiredTypedPromptIsNotAnnounced()
    // an unknown token: `spoken` is unchanged
func testTypedThenExpiredTokenIsNotAnnounced()
    // onPromptTyped first, then onPromptExpired: `spoken` is unchanged
func testPromptExpiredWhileVoiceOffIsAnnouncedOnceAtNextTurnOn() async
    // turnOff, expire, turnOn: announced; turnOff, turnOn again: not repeated
```

- [ ] **Step 2: Run and see them fail.** `FD_TEST_FILTER=VoiceLinesTests ./scripts/test-logic.sh` and `FD_IOS_ONLY=VoiceCommanderTests,FleetModelVoiceSeamTests ./scripts/test-ios.sh`.
- [ ] **Step 3: Implement.**
  - Up to 12 words are spoken whole; longer text gives its first eight. The text goes through `SpokenText.clean`.
  - `FleetModel` calls the hook beside the existing `timelineModels[id]?.promptExpired(token)`.
  - `VoiceSession` keeps its own record of spoken prompts until each is typed or expired. `VoiceTurnTracker` cannot be used: it forgets after 60 seconds, and expiry comes at 900.
  - Announce at tier 1 with the `.failed` earcon. While voice is off, store the line and say it in `turnOn`.
  - `sendPrompt` records the prompt before sending, and forgets it if the send is refused, since that is already spoken.
- [ ] **Step 4: Run both again.** Expected: pass. Also run `VoiceSessionTests`.
- [ ] **Step 5: Commit.** `fix(phone): say when a spoken prompt was never delivered`

### Task 3: "Read it" reads what is open

**Files:**
- Modify: `Sources/FleetKit/Voice/SpokenText.swift`, `Sources/FleetKit/Voice/VoiceLines.swift`
- Modify: `Sources/FlightDeckMobile/Voice/VoiceCommander.swift` (`read(more:)`, `unread`)
- Reuse: `SessionTimelineScreen.transcriptPlan(for:in:)`, `VoiceSession.readOut(_:)`, `VoiceFleetPort.fetchOpenPrompt`
- Test: `Tests/FleetKitTests/SpokenTextTests.swift`, `Tests/FlightDeckMobileTests/VoiceCommanderTests.swift`; let `FakeFleetPort.latestItems` return a failure

**Interfaces:**
- `SpokenText.planChunks(_ markdown: String) -> [String]`: the whole plan in reading order, in the sizes `chunks` uses.
- `VoiceLines.couldNotRead = "I couldn't get the text. Try again, or use the screen."`

- [ ] **Step 1: Write the failing tests.**

```swift
// SpokenTextTests
func testPlanChunksReadHeadingsTablesAndCodeAsSentences() {
    let plan = """
    # Seed the cache

    ## Steps
    - Add a key
    - Warm it

    | Topic | Choice |
    |---|---|
    | Store | Redis |

    ```swift
    let x = 1
    ```
    """
    XCTAssertEqual(SpokenText.planChunks(plan).joined(separator: " "),
        "Seed the cache. Steps. Add a key. Warm it. Topic: Store. Choice: Redis. There's a code example on screen.")
}

// VoiceCommanderTests
func testReadItReadsAnOpenPlanWhenTheAgentHasSaidNothing()
    // gate() on Seed, items = [userTurn]: spoken.last == "Seed the cache. Steps."
    // Before the fix this is "Nothing to read."
func testReadItPrefersTheOpenPlanOverAnOlderReply()
func testReadItFindsAPlanHeldOnlyInTheTranscript()
    // gate.plan nil; the ExitPlanMode toolCall item has the same callID
func testReadMoreContinuesThePlanThenEnds()
    // a long plan: each "read more" gives the next chunk, then VoiceLines.endOfReply
func testReadMoreDoesNotContinueAPlanThatClosedOrChanged()
    // after the first chunk, change the gate's callID: "read more" starts the new plan
func testReadItReadsAnOpenQuestion()
    // same line as readOut gives: VoiceLines.question(...)
func testReadItFallsBackToTheReplyWhenNoDialogIsFound()
func testReadItSaysItCouldNotGetTheTextWhenTheFetchFails()
    // for a plan with gate.plan nil, and for a last reply: VoiceLines.couldNotRead
func testApproveStillWorksAfterReadingPartOfAPlan()
    // "approve" after one chunk gives the existing readback
```

- [ ] **Step 2: Run and see them fail.** `FD_TEST_FILTER=SpokenTextTests ./scripts/test-logic.sh` and `FD_IOS_ONLY=VoiceCommanderTests ./scripts/test-ios.sh`. Check that the first commander test fails with "Nothing to read."
- [ ] **Step 3: Implement `planChunks`.**
  - Split by line into blocks. A heading, list item or paragraph becomes one sentence, with a full stop added if it has no end mark.
  - A table row becomes "Header: cell." for each non-empty cell. A code fence becomes "There's a code example on screen."
  - Each piece goes through `clean`, then everything through `chunks`.
- [ ] **Step 4: Implement the reading order in `read(more: false)`.**
  - Open plan: `gate.plan`, else `transcriptPlan` from `latestItems`.
  - Else, if the session needs input: `fetchOpenPrompt`. A question or permission request goes to `readOut`; a sign-in or nothing falls through.
  - Else the last reply, as now. A failed fetch says `couldNotRead`.
  - `unread` also records the plan's `callID`, or nil for a reply. "Read more" continues only if that still matches the session's open gate; otherwise it behaves as "read it".
- [ ] **Step 5: Offer the rest.** If chunks remain after the first, add `VoiceLines.readMoreOffer`, once.
- [ ] **Step 6: Run both again, then `VoiceSessionTests`.** Expected: pass.
- [ ] **Step 7: Commit.** `fix(phone): read it reads the open plan or question, not only the last reply`

### Task 4: Full checks, docs and merge

**Files:** `docs/FOLLOWUPS.md`, `docs/MOBILE.md`, and any comment still describing the hold (`rg -n "voiceHeld|until idle|tab is idle" Sources docs`)

- [ ] **Step 1: Update the docs.** Record the interim limits: a reply to a mid-turn prompt may be read at the wrong moment, and a drop is missed if the phone was away long enough to need a full resync.
- [ ] **Step 2: Run the full checks.** `./scripts/test-unit.sh`, `./scripts/build-ios.sh`, `./scripts/test-ios.sh`. Compare any failure with master before calling it unrelated. If the UI-test Mac can't be reached, report that the full check did not run.
- [ ] **Step 3: Whole-branch review**, then fix what it finds.
- [ ] **Step 4: Merge to master locally.** Check `git status` in the shared checkout first, and leave other sessions' files alone. Do not push.

**Not included:** replacing the installed Mac app and the phone build. Both are needed before you notice the fixes, and the Mac swap affects every open session, so each waits for your word.

## Verification

Once both builds are installed:
- With an agent mid-run, speak a prompt. It should appear in the session at once, and the Mac log should have no new `voiceHeld` line.
- With a plan open, say "read it". It should read the plan, and "read more" should continue.
- With a question open, say "read it". It should read the question and its options.
