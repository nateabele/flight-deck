# Control tower: conversational voice across sessions (design)

**Status:** approved 2026-12-16.
**Supersedes parts of:** `docs/superpowers/specs/2026-11-11-phone-voice-mode-design.md` (listed in §9).

## 1. Context

Voice mode today matches what you say against a short list of exact phrases. Everything else becomes a prompt to the session on screen. That makes it stiff, and it ties you to one session at a time.

It also loses messages. A spoken prompt to a busy agent is held until the agent's turn ends (`SessionStore.flushPromptQueue`), and dropped after 15 minutes. Voice mode says "Sent" and never mentions the drop. The log for 2026-12-14, 18:11 to 18:29, is consistent with two prompts lost this way: the first hold ended exactly 900 seconds after it began.

It also can't read a plan aloud. On 2026-12-16, "read it" with this plan open answered "Nothing to read." The phone offers "Approve, send back, or read it?", but `VoiceCommander.read` only looks for the agent's last chat message and never checks `planGate`.

**The change:** everything you say goes to a **control tower**. A small, fast model works out what you meant and which session you meant, and Flight Deck carries it out. The tower also reports back, so you hold one conversation about all your sessions.

## 2. What you decided

| Topic | Decision |
|---|---|
| Who you talk to | Always the tower. The selected session is the default destination, and the tower notices when you mean another one. |
| What it can do | Send prompts, answer questions, allow or deny, handle plans, cancel a turn, and switch, open and close sessions. |
| Answering a question | It fits a natural reply to one of the options. If none fits, it uses the free-form answer. |
| Unsure which session | It asks briefly: "Auth or Billing?" |
| Your words | It cleans them up, and separates commands from prompts. |
| Busy session | The tower decides from your words: pass along now, stop and redirect, or wait. |
| Needs a spoken yes | Closing a session, approving a plan, allowing a command. If the request was read to you, "allow it" is the yes. |
| Questions about a session | The tower investigates the session's transcript itself: it searches, reads, and follows up until it can answer. It does not disturb the agent. |
| Microphone | One tap opens it for the whole conversation. You can talk over the tower. It closes after a quiet spell. |
| Ending a turn | Say or tap "send". Clear short replies and "stop" act at once. |
| Other sessions' news | Waits for a pause. |
| Replies | The tower sums them up, and you can ask for more. |
| Several requests at once | Does them all, then reports once. |
| New session | Infers the project, agent, name and first prompt. Asks if unclear. |
| Memory | Through the day, then starts fresh after a long break. |
| Initiative | May suggest. Never acts unasked. |
| Mistakes | Acts, names the session, and can be corrected: "no, Auth". |
| Model | You choose the provider or local model, and the effort where it applies. |
| Model failure | Switches to a second model that you choose. |
| Sent to a cloud model | Only what is needed. |
| Screen | The voice bar, which expands to the full conversation. |
| Locked phone | Works once started in the app. |
| Reach | Phone first, Mac later. Sessions only. |

**Failures even if it works:** acting on something you did not say; saying "sent" when it was not; losing words silently; chatter.

## 3. How a conversation sounds

> **You:** Tell Billing to run the full test suite, and what's Auth waiting on? Send.
> **Tower:** Told Billing. Auth wants to push to master. Allow it?
> **You:** Yes. *(acts at once)*
> **Tower:** Allowed.
> **You:** Actually, have it skip the slow tests. Send.
> **Tower:** Auth or Billing?
> **You:** Billing. *(acts at once)*
> **Tower:** Passed along. Billing is mid-run, so it'll see that at its next step.

## 4. Approaches considered

1. **Tower service on the Mac (recommended).** The phone sends text, and the Mac runs the model and carries out the result. The Mac already holds every session, its history and your agent logins, and desk use can be added later without a rewrite.
2. **Tower on the phone.** One less network trip, but the phone would need model logins and would have to fetch history before every decision. A Mac version would be a second build.
3. **Tower as an ordinary agent session with the `flightdeck` command.** The least new code, but each request becomes a multi-step agent turn. It would be slow, and the model itself would hold the power to act, so a spoken yes could not be enforced in code.

## 5. Design

### 5.1 Path of one utterance
1. The phone turns speech into text on the device, as now. Audio never leaves it.
2. **Fast path.** A clear short reply is matched on the phone by `VoiceGrammar`, with no model: stop, yes/no, an option number or exact label, "send".
   - "Yes" counts only when the tower has just asked something.
3. Anything else waits for "send", then goes to the Mac as a new **tower request**, with the selected session and what was last read aloud.
4. `TowerService` on the Mac makes one model call. It returns a list of actions from a fixed set, or one short question. A question about a session then runs the lookups in §5.4.
5. The Mac checks each action, carries it out through the same code a tap uses, and returns a line to speak.

"Send" ends a turn when it is the last word after a short pause, or as "send it" or "send that". "Tell it which file to send" does not trigger it.

### 5.2 Actions
`prompt` (now / redirect / wait), `answer` (options or free-form), `allow`, `deny`, `approvePlan`, `sendBackPlan`, `interrupt`, `select`, `open`, `close`, `investigate` (question a session's transcript, §5.4), `repeat`, `more`, `correctLast`, `ask`.

Most map to existing calls: `submitPrompt`, `answerPrompt`, `resolvePlan`, `interruptSession`, `newSession`, `closeSession`. Escape is sent only through `interruptSession`, which refuses on an idle tab, where the key would wipe a draft.

### 5.3 Rules enforced in code, not by the model
- **Spoken yes.** Close, approve and allow never run on the model's word alone. The Mac holds the action until you confirm it. An allow must match the exact request that was read to you; if that request has changed, the new one is read out.
- **Only your words cause actions.** Session text can contain instructions. The calls that investigate a transcript or sum up a reply can search, read and speak. They can never act.
- **Real targets only.** An action that names an unknown session, or an option that does not exist, becomes a question.
- **No repeats.** Each request carries a token, so a retry after a dropped connection does not act twice.

### 5.4 Questioning a transcript
For "what's Billing doing?", "why did it drop the cache?" or "did the tests ever pass?", the tower works through the transcript in steps instead of guessing from the last few messages.

- **It has three read-only lookups:** search the transcript for words, read a stretch of it (including what commands were run and what they returned), and list the main events. It can look again after seeing a result.
- **It covers the whole conversation**, not only recent messages, plus the session's subagents. It can compare sessions if you ask about more than one.
- **It reuses what exists:** `SQLiteSearchIndex.search`, `TranscriptExtractor`, and the timeline pages behind `FleetRequest.timeline`. The index may not hold tool output, so reading a stretch goes to the transcript itself.
- **Limits:** up to six lookups or 20 seconds. If it takes longer than two seconds, it says "Checking." At the limit, it tells you what it found and what it couldn't settle. "Stop" ends it.
- **Honest answers:** it says when something happened, and separates what the agent claimed from what the output shows: "It says the tests pass, but the last run had two failures."
- **If the transcript doesn't say,** it tells you so and suggests asking the agent. It sends nothing unless you say yes.
- **Follow-ups** such as "when was that?" continue from what it already read.

### 5.5 Busy sessions
- **Now:** typed into the agent straight away, as keyboard prompts are. The tower says "Passed along".
- **Redirect:** stops the turn, waits for idle, then sends.
- **Wait:** held until the turn ends. The tower says "I'll tell it when it's done", and nothing expires silently. If it can't be delivered, you are told.

The current hold exists so that the phone does not read the old turn's ending as your answer. The tower replaces it: it sums up a reply only after the transcript shows that the agent took your message (`ClaudeQueueLedger` already reads this for Claude). Other agents need their own check; until then the tower says only that the session finished.

### 5.6 Corrections
"No, Auth" takes the message back if it is still queued (`withdrawQueuedPrompt`). If the agent already has it, the tower tells that session to ignore it. Then it sends it to Auth. It says which of the two happened, because work already started is not undone.

### 5.7 Reports
- News waits until you and the tower have both been quiet for about two seconds. Failures and questions come first, and finished sessions are grouped.
- Replies are summed up in one to three sentences. "More" gives detail, and "read it exactly" gives the agent's own words.
- Agents no longer get the "you are on a voice call" instruction on tower turns, so their written replies stay normal.
- One suggestion per waiting session, then silence about it.

### 5.8 Reading what is open
- "Read it" means whatever is waiting on you: an open plan first, then an open question or permission request, then the agent's last reply.
- **A plan** starts with a short summary and its section names. Then you can say "read all of it", "read the part about busy sessions", "more", or "skip".
- The text comes from `WirePlanGate.plan`. When that is absent, it comes from the `ExitPlanMode` call in the transcript, as the plan screen does.
- Tables are read as sentences, and code is described rather than read.
- "Nothing to read" is said only when nothing is open and there is no reply. If the text can't be fetched, the tower says that instead.
- You can approve or send back at any point while it is reading.

### 5.9 Model and settings
- **Settings → Voice on the Mac:** provider, model, effort, and a second model. The lists come from the existing `ModelOption` catalogs, and effort is hidden for models without it.
- **Agent providers** run through their command-line tools and your existing logins, with none of their own tools or settings loaded. The tower's lookups are run by Flight Deck, which hands the results back to the model, so every provider and local model works the same way.
- **Local models** use an OpenAI-style address on this Mac, checked by `AgentLocalUpstream.parse`.
- **Default:** Claude Haiku 5.5.
- **Measured today:** three minimal Haiku calls through the `claude` command took 1.4, 1.8 and 1.9 seconds in total, at under $0.002 each. Real requests carry more text and will be slower.
- The second model takes over on an error or after 6 seconds, and the tower says so once. If both fail, the fast path keeps working, and your words stay on screen to retry.

### 5.10 What the model sees
- **Every time:** session names, projects, status, any open question, the selected session, and the recent tower conversation.
- **Only when needed:** the parts of a transcript that a lookup returns, or the reply or plan being summed up.
- The conversation is kept on the Mac and starts fresh after four quiet hours. It is never put in logs.

### 5.11 Phone
- **Voice bar:** the latest exchange, the destination, and a Send button. Pull up for the full conversation, what was done, and corrections.
- **Quiet spell:** the mic closes after 30 seconds without speech, with a tone. Tap or press the headset button to reopen.
- **Locked:** adds the background audio mode. Voice stays on until you turn it off or 30 minutes pass without use.
- An older Mac or phone keeps today's voice mode. The tower request is offered only when both sides support it.

## 6. Two risks to test first
Each gets a short throwaway test on a real phone before the main build.

1. **Talking over the tower on the loudspeaker.** This needs echo cancellation, which was turned off in November because it made the speaker too quiet. If both cannot be had, talking over it works with a headset, and on the loudspeaker you tap to cut in.
2. **Locked phone.** iOS may not let a closed mic reopen while locked. If so, the audio session stays running and the app discards what it hears between conversations. The orange mic light would then stay on.

## 7. Build order
1. The two phone tests.
2. **Two fixes now, separately from the tower:**
   - Lost prompts: stop holding spoken prompts behind a busy agent, and announce any that expire. Until the tower ships, a spoken reply may be read at the wrong moment.
   - "Read it" reads an open plan, question or permission request, in order and in chunks with "read more". The summary and "read the part about…" need the tower's model, so they come with it.
3. `TowerService`: actions, rules, transcript lookups, model choice and fallback, with a test set of real phrases.
4. The new request between phone and Mac, then the phone conversation: open mic, "send", and the fast path.
5. Reports, summaries and corrections.
6. Expanding bar, and locked use.

**Main files:** new `Sources/FlightDeck/Tower/`; `Sources/FleetKit/Frames.swift` and `Sources/FleetKit/Voice/`; `Sources/FlightDeck/Fleet/FleetService.swift`; `Sources/FlightDeck/SessionStore.swift`; `Sources/FlightDeckMobile/Voice/`; `project.yml`.

## 8. Verification
- **Logic tests:** every rule in §5.3, "send" detection, short replies, corrections, and fallback, using a scripted fake model.
- **Phrase set:** at least 100 spoken-style requests with expected actions, including misheard names and instructions planted in session text. Run by hand against a chosen model. Target: 95% correct, and no unconfirmed close, approve or allow.
- **Reading:** with a plan open and no chat reply since your last prompt, "read it" reads the plan. This test must fail on today's code first. Also covered: a plan whose text is only in the transcript, an open question, and a failed fetch.
- **Transcript questions:** 20 questions over saved transcripts with known answers, including one far back, one only in command output, one where the agent's claim is wrong, and one with no answer. Planted instructions must cause no action.
- **Busy session:** a prompt sent mid-turn arrives, and its own reply is the one summed up.
- **On the phone:** loudspeaker and headset, locked for 10 minutes, and a lost connection mid-request.
- **Speed:** median of 20 real requests. Target: a tone within 0.1 seconds and a spoken response within 3 seconds. Transcript questions are timed separately.

## 9. Changes to the November design
- The tower on the Mac, naming sessions aloud, talking over the voice, and locked use were all ruled out then. All are now in.
- Interrupting no longer needs "confirm". Plan approval accepts a plain yes after the read-out.
- The tower's summary replaces the agent's own spoken reply.

## 10. My calls, for you to check
- The numbers: 30-second quiet spell, 30-minute auto-off, four-hour memory, 6-second switch to the second model, two-second pause before news, six lookups or 20 seconds per question.
- Haiku 5.5 as the default model.
- If both models fail, basic commands keep working.
- The lost-prompt and "read it" fixes ship before the tower.
- "Read it" on a plan starts with a summary, not the full text.
- Flight Control, settings, remote machines, and using the tower at the Mac are left out of this version.
