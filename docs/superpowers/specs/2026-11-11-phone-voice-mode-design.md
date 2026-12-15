# Voice mode on the phone: design

**Status:** draft for review, 2026-11-11.
**Builds on:**
- The "Voice Mode" research session (Claude, `aad9fd64`, 2026-09-07). It evaluated the single-session prototype and ran five research sweeps. Memory: `fleet-voice-mode-design`.
- The `voice-mode` skill (`~/.claude/skills/voice-mode/`). Its `voice-context.sh` conditions the agent to write for the ear, and `voice-speak.sh` cleans the reply for speech.
- `2026-09-29-flight-control-mobile-design.md`: its global rules (§3) and D4 (in-app attention only).

## 1. Intent

The phone already lets the maintainer watch sessions, answer their prompts and send them prompts. All of that needs eyes and thumbs on a small screen. Voice mode makes the same things work by ear and mouth while the app is open: the phone propped on a desk or mounted, or the maintainer walking around with the screen awake. The phone says what needs him, reads what an agent said, and takes his spoken answer.

The research reframe still holds, scaled down to what the maintainer chose. This is a **radio net**, not a phone call: one speaker at a time, silent by default, short speech-native lines, explicit confirmation for the few irreversible acts. The maintainer has removed three things: background operation, open-mic listening and spoken addressing.

## 2. Decisions (the maintainer's, 2026-11-11)

| # | Decision | Rejected |
|---|---|---|
| V1 | **Foreground only.** Voice mode works while the app is on screen. Leaving the foreground ends it. | Background audio mode so it works locked / in a pocket |
| V2 | **Full two-way in v1.** Hear announcements and replies; speak answers to prompts, plan decisions, interrupts, status queries and free-form prompts. | Listen-only; two-way without free prompts |
| V3 | **The agent writes its own spoken reply, as in the `voice-mode` skill.** The skill's "you are on a voice call" conditioning makes the agent reply in 1–3 spoken sentences. The phone cleans and speaks that reply. | A Mac-side summariser model; templates only |
| V4 | **Conditioning applies only to turns the maintainer speaks on the phone.** Turns typed on the Mac, or on the phone's keyboard, keep normal replies. Other sessions are announced from state. | Every session while voice is on; a per-session opt-in |
| V5 | **Push to talk with a follow-up window.** Tap or hold the on-screen mic, or press the headset play/pause button. After the phone finishes speaking a reply or question, the mic stays open about 5 s for a follow-up. No always-on mic. | Open mic + callsign wake word |
| V6 | **Focus only, no names.** Voice targets the session on screen. Off a session screen, it targets the session the phone last spoke about. There is no spoken addressing grammar. | Title-word callsigns; NATO letters |

## 3. Goals, non-goals, anti-goals

**Goals**
- Unblock any waiting Claude session by voice: permission prompts, `AskUserQuestion` forms and plan gates.
- Hear, without looking, when a session needs input, finishes or fails.
- Send a spoken prompt to the focused session and hear a spoken reply.
- No dead moments: an earcon within 100 ms of releasing the mic. Under 800 ms from end of speech to first spoken acknowledgement (median, on device, Wi-Fi to the Mac).

**Non-goals (v1)**
- Locked-screen, pocket or background use. APNs. Live Activities.
- Wake words, open mic, voice barge-in while the phone is speaking (barge-in is by press only).
- Naming sessions aloud. Spatial audio. Per-session voices.
- Cloud STT/TTS and speech-to-speech APIs. A Mac-side "tower" daemon.
- Voice conditioning for non-Claude agents (Codex, Gemini, Grok, OpenCode). They get the generic reply cleaner (§6.3).
- Any change to the desktop `voice-mode` skill.

**Anti-goals: failures even if it technically works**
- Speaking progress or chatter. If the maintainer hears something, it must be something he would act on or asked for.
- Making replies terse for turns he did not speak.
- Audio leaving the phone. Only the recognised text crosses the wire, as a normal prompt or answer does today.
- Answering a prompt that has moved on. Voice uses the same call-id derivation and `prompt_changed` refusal as a tap.
- Two voices at once. One speaker, one queue.

## 4. Experience

### 4.1 Turning it on and off
- A **mic toggle** in the Sessions list toolbar and the session timeline toolbar turns voice mode on. On first use the phone asks for microphone and speech-recognition permission.
- While voice mode is on:
  - The screen does not auto-lock (`isIdleTimerDisabled`).
  - A **voice bar** is pinned at the bottom of every screen, above the composer. It holds the mic button at the thumb, the current target ("Talking to *flight-deck seed*"), the live transcript while listening, and the line being spoken.
- Voice mode ends on the toggle, on the spoken "voice off", or when the app leaves the foreground (V1). The off earcon plays. Coming back does not turn it on again. *My call: a resumed mic the maintainer did not ask for is worse than one extra tap.*

### 4.2 What it says unprompted (announcements)
The phone announces only state changes the maintainer would act on. Every announcement starts with an earcon and names the session by its **short title**: the tab title cut to its first four words. Output naming is not addressing (V6); it is how he knows what the target just became.

| Tier | Event (from the snapshot) | Earcon | Line |
|---|---|---|---|
| 1 | `activity` becomes `waiting` with an open prompt (not `answerless`) | needs-you (rising) | "*Seed* needs you." Then, if this session is the target, the prompt itself (§4.4) |
| 2 | `apiError` appears | failed (low, broken) | "*Seed* stopped: overloaded." (the `SessionAPIError` short wording) |
| 3 | A **voice turn** on the target finishes (`busy` → `idle`) | none | The agent's reply, cleaned (§6.3) |
| 4 | Any other session finishes (`busy` → `idle`) | done (soft) | "*Seed* finished." |

Rules (my calls, from the research):
- **One speaker.** A single queue, ordered by tier, then arrival.
- **A tier 1 or 2 event never cuts a line that is playing**; it plays next. A press always cuts.
- **Coalescing.** Tier-4 events within 2 s merge into one line: "Three sessions finished." Tier-1 events within 2 s merge as "Two sessions need you," followed by the first one's prompt.
- **Flood cap.** At most six announcements a minute. Over that, tier 4 is dropped and counted ("…and four more finished" on the next status query). Tiers 1–2 are never dropped.
- **No speech for:** progress, subagents, background work, mark-read, sessions without an agent, and changes that happened while voice mode was off.
- A setting turns tier 4 off.

### 4.3 The target (V6)
- **On a session's timeline:** that session.
- **Anywhere else:** the session the phone last announced or read. With none, only fleet commands work ("who's waiting", "next").
- The voice bar always shows the target. Tapping it opens that session's timeline.
- "Next" moves the target to the next session that needs input, in Sessions-list order, and reads its prompt.

### 4.4 Hearing a prompt
When the target has an open prompt, the phone reads it in a fixed shape, then opens the follow-up window:
- **Permission:** "*Seed* wants to run Bash: `git push origin master`. Allow?" It speaks `tool` + `summary`, cleaned: code spans are spoken as words, paths shortened to the last two components.
- **Question form:** each question in turn. The header and question text, then the options numbered: "One, Rust. Two, Go. Three, something else." Multi-select adds "Say any that apply." "Something else" is offered only when the Mac drives the text row (`WireSession`'s text-answer flag).
- **Plan gate:** "*Seed* has a plan ready: *<plan title>*. Approve, send back, or read it?" The title is the first heading of `WirePlanGate.plan`; with none, "a plan".

### 4.5 Speaking
- **Tap** the mic to talk, and tap again to send. Nothing guesses where a sentence ends (changed 2026-11-13 at the maintainer's request; was ~0.8 s of silence). **Hold** to talk; it stops on release.
- The headset play/pause button acts as tap. It works through `MPRemoteCommandCenter` while the voice audio session is active, so it is best-effort: verify on device (§9).
- **Press while the phone is speaking:** speech stops at once and the mic opens.
- **Follow-up window:** about 5 s after the phone finishes a reply or a prompt read-out. A start tone sounds, then a close tone if nothing is said.
- The transcript shows live in the voice bar. Recognition is **on-device only**: `SpeechAnalyzer`/`SpeechTranscriber` on iOS 26, `SFSpeechRecognizer` with `requiresOnDeviceRecognition` on iOS 17–25. Audio never leaves the phone.

### 4.6 What you can say
The utterance is matched against a small **closed grammar** first, in the context of the target. Anything that does not match is a free-form prompt.

| Say (examples; matching is lenient) | Does | Confirm |
|---|---|---|
| "stop", "quiet" | Cuts speech and clears the queue | none |
| "voice off" | Ends voice mode | none |
| "say again" | Replays the last line | none |
| "who's waiting", "status" | A digest: "Two need you: *Seed*, *Auth*. One stopped. Five working." | none |
| "next" | §4.3 | none |
| "read it", "read more" | Reads the target's last reply, cleaned, in chunks of about 40 words; "more" continues | none |
| "open it" | Opens the target's timeline | none |
| *Permission prompt:* "allow", "yes" / "deny", "no" | `prompt.answer` allow / deny | none: the read-out was the question (§4.4) |
| *Question:* "two", "Go", "one and three", "something else: use SQLite" | `prompt.answer` with selections; a multi-question form walks each question, then sends once | implicit (§4.7) |
| *Plan gate:* "approve" | `plan.resolve` approve | **readback** |
| *Plan gate:* "send back, <feedback>" | `plan.resolve` approve:false + feedback | implicit |
| "interrupt", "cancel that" | `session.interrupt` | **readback** |
| anything else | `session.prompt` to the target, `voice: true` | implicit |

### 4.7 Confirmation
- **Implicit (the default).** The phone acts and says what it did in two or three words ("Sent." / "Answered: Go."). The recognised text stays on the voice bar with **Undo for 2 s** before the command is sent; "stop" or a tap on Undo cancels it. *My call: the screen is in view (V1), so a visible undo beats a spoken confirm for every prompt.*
- **Readback (irreversible acts only).** The phone restates in canonical form and waits up to 8 s for "confirm": "Approve the plan for *Seed*. Say confirm." Anything else cancels it. "Roger" or "yes" is **not** accepted as a readback, only "confirm", in line with the aviation finding.
- **No match on a prompt answer.** Up to 2 retries: the first is "Say a number, one to three." The second re-reads the options. Then it says "Use the screen" and leaves the card up.
- **Superseded.** If the Mac answers `prompt_changed`, the phone says "That question moved on" and reads the new prompt.
- **Disconnected.** Once: the failed earcon and "Lost the Mac." Commands are refused with "Not connected." Nothing is queued to send later.

## 5. Voice turns on the Mac (V3, V4)

The agent writes the spoken reply; only voice-started turns are conditioned.

1. **Wire.** `session.prompt`, `prompt.answer` and `plan.resolve` gain an optional `voice: Bool`, which defaults to `false` when absent.
   - The Mac's decoder is a keyed container that ignores unknown keys (`Frames.swift:692-757`), so an older Mac treats the frame as an ordinary prompt with a normal reply. Older phones never send it.
   - Adding an associated value touches every pattern match on these cases: `FleetService`, `ControlScope.swift:103-113`, `CLIRunner.swift:270` / `:503` and the phone. That is expected work. No new enum cases are added.
2. **Marker.** A one-shot file for the tab: `$FLIGHT_DECK_EVENT_DIR/voice-turns/<tab id>`.
   - Tabs already get `FLIGHT_DECK_EVENT_DIR`, split by build (`ClaudeAdapter.swift:189-196`, `ClaudePluginLocation.swift:28-43`). The app state dir is not reachable from a hook, and a new env var would miss tabs that are already open.
   - It holds the hook event it is meant for, `UserPromptSubmit` or `PostToolUse`, and for `PostToolUse` the `tool_use_id` of the answered call.
   - **Spoken prompt:** written when the Mac actually types the prompt (`flushPromptQueue`'s `onSent`), not when it accepts the frame. Prompts can wait in the queue up to 900 s (`phonePromptWindow`, `SessionStore.swift:8346`). *My call:* if the prompt waited more than 60 s before it was typed, no marker is written. By then the maintainer has likely left voice mode, and an unconditioned reply is the safe miss.
   - **Spoken allow or question answer, or plan approve:** written when the Mac drives the answer. Its `tool_use_id` is the answered call. A long tool call (a test suite) can take minutes, so there is no clock.
   - **Spoken deny or plan send-back: no marker.** A rejected tool call fires no `PostToolUse`. Putting the voice text into the feedback string would leak it into Plannotator and the stored feedback. *My call:* these turns stay unconditioned. The phone says "Denied." or "Sent back." and does not wait for a reply. A revised plan arrives later as a tier-1 announcement.
   - **Discard:** a `PostToolUse` marker is deleted by the tab's next `UserPromptSubmit` or `Stop` if it was not consumed first. So a missed marker can never condition an unrelated later turn (V4).
3. **Hook.** A new plugin hook is registered beside `record.sh` on `UserPromptSubmit`, `PostToolUse` and `Stop`. It is a thin `voice-turn.sh` that runs `"$FLIGHTDECK_CLI" voice-turn`, the same pattern as `record.sh`: the payload needs a real JSON parser to read `tool_use_id`, and the CLI starts in a few ms.
   - If a marker exists for `$FLIGHT_DECK_SESSION_ID` and matches this event, and for `PostToolUse` this `tool_use_id`, the hook prints the voice text as context and deletes the marker. A plain stdout print serves `UserPromptSubmit`; `hookSpecificOutput.additionalContext` serves `PostToolUse`. On `Stop` it only discards.
   - It never fails, and it prints nothing when there is no match or no `FLIGHT_DECK_EVENT_DIR`. That is the same contract as `session-start.sh` and `record.sh`.
   - **The builder must confirm on the installed Claude Code that `PostToolUse` context reaches the model.** If it does not, answer-started turns go unconditioned in v1, and the reply cleaner (§6.3) covers them.
4. **Text.** `Resources/ClaudePlugin/context/voice-turn.md` is adapted from the skill's `voice-context.sh`. It keeps: on a voice call; one to three short sentences; lead with the answer; no markdown or code read aloud; long detail goes to a file and gets one sentence; when unsure, say less. It changes three things:
   - It drops the `say`-for-progress instruction, which would speak on the Mac.
   - It drops "never use click menus". On the phone, `AskUserQuestion` is answerable by voice. The text instead asks for at most four options with short labels.
   - It says the conditioning covers this turn only.
   - (Added 2026-12-09.) It says the words came from speech recognition: read them for what was meant, trying words that sound alike when one makes no sense, and ask only when two readings would act differently.
5. **Not touched:** the skill's `/tmp/claude-voice-*` flag and its `say` hooks. If the maintainer has the desktop skill on as well, the Mac also speaks. That is his setup, and nothing here detects it.

## 6. Phone architecture

New code in `Sources/FlightDeckMobile/Voice/`, with the pure logic in FleetKit so the macOS test target covers it.

### 6.1 Parts
- **`VoiceSession`** (`@MainActor`, owned by the app):
  - Owns the audio session: `.playAndRecord`, mode `.default` (`.voiceChat` held the speaker at call volume, too quiet even at max; changed 2026-11-13), `.allowBluetoothHFP`, `.defaultToSpeaker`.
  - Owns the on/off state, the idle-timer override, foreground observation (V1), and the headset remote command.
  - It ends on `scenePhase != .active`.
- **`Announcer`** (pure, FleetKit): `(previous snapshot, next snapshot, voice-turn ids, now) → [Announcement]`. It holds the tier, coalescing and flood-cap rules of §4.2, with an injected clock.
- **`SpeechQueue`**: one `AVSpeechSynthesizer` plus an earcon player on the same audio session. It handles priority insert, cut-on-press, "say again" history (last 10 lines) and the follow-up-window trigger.
- **`Listener`**: a protocol with two implementations, `SpeechAnalyzer` (iOS 26+) and `SFSpeechRecognizer` (on-device). It streams partial and final text, and it handles hold, tap and endpoint.
- **`VoiceGrammar`** (pure, FleetKit): `(utterance, VoiceContext) → VoiceIntent`. `VoiceContext` holds the target's open prompt (`OpenPrompt`), plan gate, connection and session list. Option matching uses numbers ("one"…"nine", "first"…), case-insensitive label match, and a small edit-distance tolerance. Ambiguity returns `.noMatch`, never a guess.
- **`VoiceCommander`**: turns a `VoiceIntent` into FleetModel commands with `voice: true`. It owns the 2 s undo and the 8 s readback.
  - Today `FleetModel` has only `sendPrompt` and `answerPrompt` (`FleetModel.swift:800`, `:927`). `resolvePlan` is sent from `PlanReviewModel.swift:68`, and nothing on the phone sends `.interruptSession`.
  - The builder adds `resolvePlan` (shared with `PlanReviewModel`, not duplicated) and `interrupt` to `FleetModel`.
  - `prompt`, `answerPrompt` and `resolvePlan` mint a fresh idempotency token per spoken command, as the cards do. `interruptSession` takes no token (`Frames.swift:763-764`).
  - **Interrupt applies only while the target is `busy`.** The Mac refuses it while the tab is waiting (`SessionStore.swift:12423`). On a waiting target, "cancel that" gets "It's waiting on you, not working."
- **`SpokenText`** (pure, FleetKit): §6.3.

### 6.2 Where the reply comes from
- **On the target's timeline:** the timeline model already has the items. When a voice turn ends, the phone speaks the last assistant text item of that turn.
- **Elsewhere,** for "read it" or a voice turn finishing off-screen: fetch the latest timeline page through the existing history request and take the same item.
- **"Voice turn" on the phone** starts at one of two points:
  - for a spoken prompt, the `FleetEvent.promptTyped` for its token (`PromptOutbox.swift:7-10`), not the ack, because an ack means only that the prompt is queued;
  - for a spoken allow or answer, the ack.

  It ends when the tab goes `idle`, or when a non-voice prompt is typed. A spoken prompt that waited over 60 s is not a voice turn, matching §5.2.
- *My call:* the phone tracks this itself, and the Mac does not echo it on the wire.
- If voice mode is off by the time a voice turn ends, nothing is spoken; the short reply sits on screen.

### 6.3 Cleaning text for speech
`SpokenText.clean` is a Swift port of the cleaning in `voice-speak.sh`:
- drop fenced code
- turn inline code into its words
- strip emphasis, headers and bullets
- links become their text
- drop table pipes
- flatten whitespace

Additions:
- Paths are shortened to their last two components.
- Hex ids of 7 or more characters are spoken as "a commit" or "an id".
- **Unconditioned replies** (non-Claude agents, and turns that went unconditioned) are cut to the first two sentences or 40 words, then "Say read more for the rest."
- A reply with nothing speakable becomes "*Seed* replied with code. It's on screen."

### 6.4 Settings (phone Settings screen)
Voice (system voices, with Premium/Enhanced listed first when installed), rate, follow-up window (off / 3 / 5 / 8 s, default 5), tier-4 announcements (on/off), earcons (on/off).

## 7. Constraints
- The iOS deployment target stays 17.0. The iOS 26 recogniser sits behind availability checks.
- `Info.plist` gains `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription`. No `UIBackgroundModes` (V1).
- Global rules of the mobile spec §3 apply. In the words a person reads or hears: "agent", not "seat"; "tasks", not "beads". No invented numbers. Stale honesty: a disconnected phone does not announce state changes it cannot confirm.
- The wire change is additive and optional-keyed (§5.1). No enum cases are added (memory: `wire-enum-cases-are-atomic`).
- Prompts reach the phone the way they do today: derived by `OpenPrompt.find` from the transcript, or carried in `WireOpenPrompt` (`Wire.swift:179-202`) for agents whose transcript cannot hold them. Plan gates are carried in `WirePlanGate.plan` (`Wire.swift:77-79`). Voice adds no new prompt channel.

## 8. Left to the builder
- Earcon sound design (four short sounds, each under 400 ms, bundled as audio files).
- The exact lenient-matching rules and the synonym lists, within §4.6.
- Voice bar visual design within the mobile spec's rules. Show renders before committing (memory: `show-ui-options-as-renders`).
- Whether hold and tap share one control or need a long-press threshold.
- Chunking for "read more".

## 9. Testing
- **FleetKit unit tests (macOS + iOS):**
  - `Announcer`: tiers, coalescing windows, flood cap, voice-turn tracking, "changes while off are silent".
  - `VoiceGrammar`: every row of §4.6, ambiguity → `.noMatch`, multi-select, "something else" only when supported.
  - `SpokenText`: fixtures from real transcripts, including the skill's known cases.
  - Wire: `voice` round-trips and decodes absent as `false`.
- **Mac unit tests (`test-unit.sh`):** prompt marker written at typing, not acceptance, and skipped past 60 s of queueing; answer marker carries the call id; no marker for deny or send-back; `flightdeck voice-turn` consumes only on the matching event and `tool_use_id`, discards on `UserPromptSubmit`/`Stop`, prints the text once, and prints nothing without `FLIGHT_DECK_SESSION_ID` or `FLIGHT_DECK_EVENT_DIR`.
- **On device (required before calling it done; simulator and unit tests cannot show these):**
  - Echo cancellation with speaker output.
  - The headset button through `MPRemoteCommandCenter`, with AirPods and with wired EarPods.
  - Both recognisers.
  - `PostToolUse` context reaching the model (§5.3).
  - Measured latency: release → earcon, and end of speech → first ack audio. Median of 20 tries, reported with the numbers.
  - Leaving the foreground ends voice mode cleanly.
  - No UI tests run on this Mac (memory: `no-ui-tests-on-this-mac`).

## 10. My calls, for checking
1. Coming back to the foreground does not resume voice mode (§4.1).
2. Announcements name sessions by short title, though addressing is focus-only (§4.2).
3. Tier/coalescing/flood-cap numbers: 2 s windows, 6 a minute (§4.2).
4. Permission "allow" needs no readback; plan approve and interrupt do; only "confirm" counts (§4.6, §4.7).
5. Free prompts and answers send after a 2 s visible undo instead of a spoken confirm (§4.7).
6. Barge-in is by press only; the phone does not listen while it speaks (§4.5).
7. On-device recognition only; `SFSpeechRecognizer` fallback for iOS 17–25 (§4.5).
8. Conditioning is one-shot per voice frame through a Mac marker + plugin hook. Answer-started turns depend on `PostToolUse` context, which is unverified (§5.3).
9. The phone, not the wire, tracks which turns are voice turns (§6.2).
10. Unconditioned replies are cut to two sentences / 40 words with "read more" (§6.3).
11. A spoken prompt that waited over 60 s in the Mac queue before being typed is not conditioned (§5.2).
12. Spoken deny and plan send-back are never conditioned; the phone speaks a short ack and waits for no reply (§5.2).
