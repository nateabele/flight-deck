# The new-project skill and its stage

Status: in build, 2026-12-15. Extends `2026-12-14-guided-builders-design.md` §1 and §5.

**Intent.** A person who does not write code clicks "No" and must never face an empty prompt. The
`new-project` skill runs the conversation in the real terminal. A panel beside it, the *stage*, shows what
the conversation has produced and offers the next things to say. Each side drives the other.

Look and behaviour: option B in `2026-12-15-guided-onboarding-mockups/terminal-options.html` (main checkout,
open it with `?step=0…3`), in the style of `WelcomeScene` and `FirstRunSheet`.

## What the person sees

1. The tab opens and Claude speaks first: "What would you like to make?"
2. Beside the terminal: a flight route with five stops, and up to four keys under it. A stop gets its words when it is settled. Stops ahead are names only, and none can be clicked (2026-12-16: the clipboard this was at first read as a form to type in).
3. Pressing a key types its sentence into the terminal, visibly, and sends it. Typing works at any time.
4. The plan fills in as they talk. When it is complete, "Looks right" approves it.
5. While Claude builds, the plan stays up with a line saying so. When there is something to try, the
   product takes the plan's place, live, with a way back to the plan.

## Contract

Shared types, in GuideKit (Foundation only):

```swift
public struct GuideKey: Codable, Equatable, Sendable { public var label: String; public var says: String; public var note: String? }
public enum StageChange: Codable, Equatable, Sendable { case keys([GuideKey]), show(URL), building(String?) }
public enum StageRules { public static func check(_ change: StageChange) throws -> StageChange }   // trims, refuses with a sentence
```

Agent to stage, through `fd-guide` (exit 0 done, 2 refused with one sentence, 69 no stage open; the skill goes on in every case):

- `fd-guide plan "Saturday Bread" [--ready]`, with the plan on stdin, a line `---`, and the reply's keys, one a line as
  `Label | What it says | note`. One command a turn: it writes the plan whole, sends the keys and prints nothing, because the
  person watches. `--ready` then waits for the approval, with the exit codes of `fd-guide brief request-confirm`.
- `fd-guide keys`, with keys on stdin in the same way, when the plan stays as it is; `fd-guide keys --clear`
- `fd-guide keys '[{"label":"My regulars","says":"My regulars. They already know us."}]'`, the first form, still works
- `fd-guide show http://localhost:3000`; with the address already on show it loads the page again, at the place the person is
- `fd-guide building "Adding your prices"`

They reach the app as the local-only control op `guide.stage`, for the calling tab. A phone or another tab cannot send it.

Rules (`StageRules`): 1 to 4 keys; label at most 24 characters, says 300, note 40; one line each; visible
characters only; `says` never starts with `/` or `!`. `show` takes only `http` on `localhost`, `127.0.0.1` or `[::1]`.

The plan itself has no command. The stage watches `.guide/direction.md` and shows its five sections. The skill writes
that file as a draft after each answer, through `fd-guide plan`.

Stage model, in the app (`@MainActor final class GuideStage: ObservableObject`, one per guided tab):
`plan: [PlanSection]`, `keys: [GuideKey]`, `turn: .theirs | .working | .typing | .dialog`, `product: URL?`, `building: String?`,
`approval: .notReady | .ready(digest) | .approved | .changed(digest)`; `press(_ key)`, `approve(digest:)`, `talkAbout(_ section)`.

## Rules that must hold

1. **Keys belong to one reply.** They appear when the turn ends and go at the moment anything is sent, typed or pressed.
   "What would you like to make?", and any question before there is a plan, has one key of Flight Deck's own ("Help me find an idea"), so claude asks it with no command before its first words.
   Then come the keys the skill sent in that turn. If it sent none: "You decide", "Give me an example", "Why do you ask?"
   after a question, and "What's next?", "Explain what you did" otherwise.
2. **A key only types a sentence.** Never over a half-typed prompt: with text in the prompt the keys dim and say "Press
   Return to send yours." New keys ignore presses for half a second.
3. **Approval is Flight Deck's own button, never an agent's key.** It follows the brief card's rules: it approves the exact text on
   screen (digest), only after that text has been up for a second and has been read to its end. A changed brief after approval shows what
   changed, with "Approve the change" and "Keep the old plan".
4. **The stage never hides a question.** If the terminal shows a dialog, the keys become its choices when Flight Deck can read it.
   Otherwise they go, and one line says "Claude is asking you something in the terminal.", with how to answer under it.
   Asked whether to trust the empty folder Flight Deck has just made, the stage puts "Yes, I trust this folder" first and says
   who made it. The person answers it, here as for every other folder, where claude's own order stays.
   Claude's own setup screens count, though claude reports no status until they are done.
   A turn that failed offers nothing that would fail again: "Claude is not signed in" says to type /login, and
   "Claude could not answer" has one key, "Try again". *(Both added after the first live runs.)*
5. **The terminal stays usable.** It keeps at least 80 columns; when the window is too narrow, the plan folds into a strip above the keys.
   The panel can be closed and brought back from the View menu, and the choice is remembered.
6. Only for a guided tab with the role `guide`, of a person whose answer was not "Yes". A coder sees no change anywhere.
7. VoiceOver reads the plan, the keys and whose turn it is. Reduce Motion stops all movement.

## Opening

The first guided tab, and any new tab in a guided project with no brief, starts claude with `/fd:new-project` as its opening prompt: once, for a new
conversation, never on a resume, a restore or a fork. Claude's own setup screens come first and the prompt waits behind them. Other agents get the same
request as their first message, in words.
