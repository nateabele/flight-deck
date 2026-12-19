import Foundation
import OSLog

/// Claude Code's input box, typed into and submitted.
///
/// **This is `SessionStore.inject`'s body, moved rather than rewritten.** What stayed behind
/// is the store's own bookkeeping — the capability question, the idle-status gate, finding
/// the injector, and the mid-injection mark that keeps a rename from racing a queued prompt.
/// What came here is everything that is *claude's*: `InputBar`'s one-row box, and a
/// kill-and-yank dance that works only because Claude Code keeps a deleted-text ring.
///
/// The gates below, and why each one:
///
/// - **One row only.** Ctrl+U kills a single logical line and yank-pop *replaces* rather than
///   appends, so a draft spanning rows cannot be taken apart and put back — so a multi-row box
///   is refused untouched.
/// - **The kill probes; it does not gate typing.** Claude Code renders its rotating placeholder
///   hint in exactly the same shape as a real draft (see `InputBar`), so the screen cannot be
///   trusted to say whether the buffer is empty — and an idle box shows that placeholder, so
///   treating "the kill removed something" as "a draft is here, defer" refused to type into
///   idle boxes and broke 100% of sidebar renames. So `submit` reads the box, kills the line,
///   then types the pending text and Returns it regardless (Claude queues it if a turn is
///   running), and uses the before/after change ONLY to decide whether it owes a draft back: if
///   the kill removed real content, the draft is yanked back out of the ring AFTER the text was
///   submitted.
/// - **A draft is never clobbered.** The text is typed *around* a draft, not over it — the yank
///   puts the draft back — and when the request is superseded mid-settle the text is not typed
///   at all but a killed draft is still yanked back, because leaving someone's half-written
///   thought destroyed is the one outcome the whole dance exists to prevent.
/// - **Return waits until claude has drawn the paste.** See `pressReturnOnceThePasteShows`.
///
/// `sendText` and `sendReturn` are separate because a paste is not typing — see
/// `TextInjecting.sendReturn()`.
struct ClaudeTextChannel: AgentTextChannel {
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "claude")
    /// Claude shows this in the input box when messages are queued behind a running turn — the
    /// input itself is empty and typing appends another queued message, so it is a hint, not a
    /// draft. Version-pinned to Claude Code's wording (verified 2.1.268 **by hand — this one is
    /// deliberately NOT machine-checked**, unlike the sibling claims now carried as rows in
    /// `scripts/adapterprobe/capabilities.py`; the reason it is safe to leave unchecked is the
    /// paragraph below, not an absence of drift). Only `isComposerEmpty`
    /// reads it now, and `isComposerEmpty` only feeds the `composer=` diagnostic string
    /// (`promptTypingComposerState`) — nothing gates typing on it. So a wording drift merely
    /// mislabels that log line; it can never cause a clobber, because injection is gated on
    /// `hasComposerBox` and `submit()` kills-and-compares regardless.
    static let queuedMessagesHint = "Press up to edit queued messages"

    /// The same, after a turn that claude could not run at all, for a bad key or sign-in (2.1.348). Read as
    /// a draft, it told somebody who had typed nothing to "Press Return to send yours."
    static let resendHint = "Once fixed, resend your message"
    private static let fixedHints: Set<String> = [queuedMessagesHint, resendHint]

    /// How many settle hops Return waits for the paste to show before it goes out anyway:
    /// 16 × `SessionStore.injectionSettle`'s 120ms, about two seconds. A claude still busy
    /// that long after the paste is rare, and a screen this build cannot read must not hold
    /// the text unsent for ever, which is the failure this wait exists to prevent.
    static let pasteWaitHops = 16

    /// Does the composer on `viewport` show `text`, i.e. has claude read the paste?
    ///
    /// Compared with all whitespace removed, so the points where a long message wraps onto
    /// the box's next row cannot hide it. Only the last 24 characters are compared: a box too
    /// short for the whole message keeps its cursor end in view, and 24 characters is enough
    /// that an unrelated draft does not match by chance. claude folds a large paste into a
    /// `[Pasted text #1 +N lines]` chip instead of drawing it, and the chip proves the read
    /// just as well.
    static func showsPaste(_ text: String, inViewport viewport: String) -> Bool {
        guard let bar = InputBar.read(fromViewport: viewport) else { return false }
        let box = String(bar.rows.joined().filter { !$0.isWhitespace })
        if box.contains("[Pastedtext") { return true }
        let tail = String(text.filter { !$0.isWhitespace }.suffix(24))
        return !tail.isEmpty && box.contains(tail)
    }

    /// **Return goes out only after claude has drawn the paste in front of it.**
    ///
    /// claude folds a Return into the paste when it reads both in ONE chunk: the text sits in
    /// the box with a newline after it and no turn starts. ghostty writes the paste and the
    /// Return from one main-thread tick, so they reach claude as one chunk whenever claude is
    /// slow to read. A tab a few seconds into its own startup is slow to read, which is how
    /// `flightdeck send` to a freshly opened tab came to type its message and never submit it
    /// (session `94CCDAC4`, 2026-11-08). Replayed byte for byte against claude 2.1.319 in a
    /// pty, the one-chunk write left the text unsent in 8 of 10 runs; the same bytes with the
    /// Return written after claude had read the paste submitted in 5 of 5.
    ///
    /// **A fixed delay is not enough, which is why this is not codex's fix.** A delay opens a
    /// gap on the wire, but a claude still busy when the delay ends reads both writes in one
    /// chunk all the same. claude draws the paste only after it has read it, so the paste on
    /// screen is the proof, and this polls for it one settle hop at a time. After
    /// `pasteWaitHops` without it, Return goes out regardless: that is what every submit did
    /// before, and a screen that never shows the paste must still not leave it unsent.
    ///
    /// At least one hop always passes before Return, even when the paste shows at once.
    /// `SessionStore.inject` keeps the tab marked mid-injection until `finish` runs, so no
    /// second drive can type into the box while this waits.
    private func pressReturnOnceThePasteShows(
        _ text: String,
        into injector: TextInjecting,
        hopsLeft: Int,
        settle: @escaping (@escaping () -> Void) -> Void,
        then finish: @escaping () -> Void
    ) {
        settle {
            let shown = injector.readViewport().map { Self.showsPaste(text, inViewport: $0) } ?? false
            guard shown || hopsLeft <= 1 else {
                return pressReturnOnceThePasteShows(text, into: injector, hopsLeft: hopsLeft - 1,
                                                    settle: settle, then: finish)
            }
            if !shown {
                Self.logger.notice("paste never showed in the composer; Return sent after the bound")
            }
            injector.sendReturn()
            finish()
        }
    }

    func isComposerEmpty(_ injector: TextInjecting) -> Bool {
        guard let viewport = injector.readViewport(),
              let bar = InputBar.read(fromViewport: viewport),
              bar.rows.count == 1
        else { return false }
        let content = bar.content.trimmingCharacters(in: .whitespaces)
        return content.isEmpty || Self.fixedHints.contains(content)
    }

    /// **The empirical fact everything here rests on: claude's composer is the FULL box.** A
    /// `─` rule sits on the line immediately above the `❯` marker, AND the run it opens is
    /// closed by a rule somewhere below rather than trailing off the bottom of the viewport.
    /// Verified against every fixture in `Fixtures/Claude/`: idle, mid-turn streaming, the
    /// just-submitted echo, and the rotating placeholder hint all carry both rules — the echo's
    /// box simply holds a blank row between them, see below; every permission prompt and
    /// `AskUserQuestion` dialog — including the tricky case where the cursor has been arrowed
    /// down to the list's last, unruled row — carries at most one, and a bare shell's own
    /// `❯`-drawing prompt carries neither.
    ///
    /// **Both rules, not one.** A dialog's own list is itself closed by a rule (`InputBar.read`
    /// relies on exactly that to end a reading), so checking only "closed by a rule" would pass
    /// on every `question-*` capture. And the list's last row sits directly under that same
    /// closing rule, so checking only "a rule immediately above" would pass on that row too.
    /// Only requiring both rejects every dialog shape while still accepting a real composer,
    /// whose second rule is the footer beneath it — never a dialog's list.
    ///
    /// **A blank row inside the box does not close it.** The search for the closing rule skips
    /// blank rows rather than bailing on the first one, because claude's box grows a row the
    /// instant a prompt is submitted: the echoed prompt sits on the `❯` row and the row beneath
    /// it is empty, then the footer rule. `busy-echo-only.captured` is that screen — index 5
    /// rule, index 6 echo, index 7 blank, index 8 rule, then the same status chrome
    /// `idle-empty-box` carries.
    /// Bailing on the blank row refused it, which lost a sidebar rename every time one landed
    /// while a submit was in flight, and put this gate at odds with `InputBar.read` (which reads
    /// the same capture as the one row `submit` requires) and with `isKnownNonComposer` (whose
    /// tests list `busy-echo-only` as a composer).
    ///
    /// Stated honestly: **nothing in the corpus depends on the bail** — removing it changes
    /// exactly one of the 21 `Fixtures/Claude` captures, this one, and all fifteen dialogs are
    /// already refused above by the rule-immediately-above test or for carrying no usable marker
    /// (`ClaudeComposerDetectorTests.testEveryDialogCaptureIsRefused` pins that). That is not the
    /// same as the bail being provably unnecessary in general; it is why the corpus assertion
    /// exists, so a future capture that *would* need it fails loudly instead of being admitted.
    ///
    /// **Presence, not emptiness.** This is `SessionStore.inject`'s gate now, replacing the
    /// status-file activity check — see `AgentTextChannel.hasComposerBox`. Whether the box is
    /// empty enough to type into is `submit`'s question, and its kill-probe answers it: it kills
    /// the line and compares, types the text regardless — Claude queues it mid-turn — and yanks
    /// a killed draft back afterward so a draft is typed around, never clobbered. This check only
    /// asks whether a real composer is there to probe at all, as opposed to a dialog, a shell,
    /// or a screen this build cannot read.
    static func isComposerBox(_ viewport: String) -> Bool {
        let lines = viewport.components(separatedBy: "\n")
        guard let start = lines.lastIndex(where: { $0.first == InputBar.claudeMarker }),
              start > 0, InputBar.isRule(lines[start - 1])
        else { return false }
        for line in lines[(start + 1)...] {
            if InputBar.isRule(line) { return true }
        }
        // Ran off the bottom of the viewport without closing — not the shape a real composer
        // ever leaves on screen, so refuse rather than guess. This is now the only thing that
        // refuses a dialog list whose cursor has been arrowed onto its last, unruled row (see
        // `ClaudeComposerDetectorTests.testTheLastUnruledRowOfADialogListIsNotAComposer`): the
        // blank line under that row used to refuse it, and no longer does.
        return false
    }

    func hasComposerBox(_ injector: TextInjecting) -> Bool {
        guard let viewport = injector.readViewport() else { return false }
        return Self.isComposerBox(viewport)
    }

    /// See `AgentTextChannel.draft`. The screen cannot tell claude's rotating placeholder from a
    /// draft by colour (`InputBar`), so it is told by its shape: every hint claude rotates
    /// through is `Try "…"`. A real draft of exactly that shape is read as empty — the one way
    /// this loses text, and a far rarer one than the alternative, pasting the hint into the next
    /// composer as if the user had typed it.
    func draft(_ injector: TextInjecting) -> String? {
        guard let viewport = injector.readViewport(), Self.isComposerBox(viewport),
              let bar = InputBar.read(fromViewport: viewport)
        else { return nil }
        let text = bar.rows.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return Self.isPlaceholder(text) ? "" : text
    }

    /// The empty box's looks: the rotating `Try "…"` hint, and the fixed ones.
    static func isPlaceholder(_ text: String) -> Bool {
        text.isEmpty || fixedHints.contains(text)
            || (text.hasPrefix("Try \"") && text.hasSuffix("\"") && text.count > 6)
    }

    /// The footer of most claude dialogs, and of no composer: a permission prompt shows
    /// `Esc to cancel · Tab to amend`, an `AskUserQuestion` `Esc to cancel`, the unprompted
    /// auto-mode nudge `Enter to confirm · Esc to cancel`. The words are more stable than the
    /// box-drawing around them, but not fixed: 2.1.347 changed their casing. The dialogs that
    /// never print them (the review steps, the `/login` menu, the `/chrome` panel) are caught by
    /// the other two shapes in `isKnownNonComposer`. `ClaudeDialogVetoTests.dialogs` lists every
    /// capture.
    ///
    /// **Matched whole, never shortened to an `Esc to ` prefix.** A running turn's interrupt
    /// hint begins with those same words, and injection must stay allowed mid-turn because
    /// claude queues what it receives. `CodexTextChannel.dialogFooterTokens` states the same
    /// constraint, where it is a live collision with codex's captured `esc to interrupt`.
    ///
    /// This is the casing claude printed until 2.1.347, which draws `esc to cancel`: see
    /// `hasDialogFooter`.
    static let dialogFooterToken = "Esc to cancel"

    /// claude's dialog footer in either casing. 2.1.347 draws its hints in lower case
    /// (`enter to confirm · esc to cancel`, `workspace-trust-worktree-347.captured`), and matching only
    /// the old casing let a prompt be typed into its folder-trust screen.
    ///
    /// The old casing matches anywhere. Any other is held to the rules of `ScreenPromptReader.panel`'s
    /// hint: a whole ` · `-separated segment of a line, with no `❯` line below it. An agent can print
    /// such a line itself (a diff, a search result, prose about codex), and above a composer it is only
    /// text: a veto there refuses every injection until the line scrolls away.
    static func hasDialogFooter(_ viewport: String) -> Bool {
        if viewport.contains(dialogFooterToken) { return true }
        let lines = viewport.components(separatedBy: "\n")
        guard let footer = lines.lastIndex(where: {
            $0.split(separator: "·").contains {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == dialogFooterToken.lowercased()
            }
        }) else { return false }
        return !lines[(footer + 1)...].contains {
            $0.trimmingCharacters(in: .whitespaces).first == ChoiceDialog.claudeMarker
        }
    }

    /// **The one dialog shape in the corpus that carries no `Esc to cancel` footer at all:**
    /// `question-two-review`'s confirmation step — `Ready to submit your answers?` closed by
    /// `❯ 1. Submit answers` / `  2. Cancel` — is a plain confirmation, not a cancellable
    /// prompt, so it never prints that token.
    ///
    /// What it shares with most other dialogs, and with nothing a composer draws, is the
    /// marker-plus-number shape `ChoiceDialog.hasNumberedRowAtMarker` recognises.
    ///
    /// The converse also holds, which is why neither rule may be dropped for the other:
    /// `question-checkbox-submit-focused` puts the marker on the UNNUMBERED action row
    /// (`❯    Submit`), so no numbered row sits at its marker and only `Esc to cancel`
    /// catches it.
    ///
    /// `❯` is stated here rather than defaulted there for the reason
    /// `ChoiceDialog.focusedRow` gives: codex draws `›`, and an agent that inherited claude's
    /// glyph would be reading claude's screen grammar off somebody else's screen.
    static func hasNumberedMarkerRow(_ viewport: String) -> Bool {
        ChoiceDialog.hasNumberedRowAtMarker(inViewport: viewport, marker: ChoiceDialog.claudeMarker)
    }

    /// Any recognised dialog shape is enough. They are independent on purpose: the footer is
    /// copy claude can reword in any release, the row shape is layout it can restyle, and a
    /// screen only has to trip one of them to be refused.
    ///
    /// **The third shape is 2.1.346's framed panel** (`/chrome`, `chrome-panel-346.captured`),
    /// which has neither: its hint is `↑/↓ to navigate · enter to select · esc to close` and
    /// its rows are unnumbered. It is matched by `ScreenPromptReader.panel`'s whole reading (the hint with a
    /// rule under it and no `❯` below, one cursor inside the frame), never by the hint's words
    /// alone. Those words can appear in scrollback, and a veto that fires on scrollback refuses
    /// every injection for as long as they stay on screen.
    static func isKnownNonComposer(_ viewport: String) -> Bool {
        hasDialogFooter(viewport) || hasNumberedMarkerRow(viewport)
            || ScreenPromptReader.panel(inViewport: viewport) != nil
    }

    /// Unreadable screen means *no veto*, not a veto — the fail-open direction
    /// `AgentTextChannel.isKnownNonComposer` documents. Answering true here would make a
    /// transient read failure look exactly like a dialog and drop the message.
    ///
    /// **The caller does not rely on that nil passing through, and must not start.**
    /// `SessionStore.injectionGate` reads the viewport itself before asking this on the
    /// `.live` path, precisely because this answer is "unsure", not "clear" — see the comment
    /// there. The `.unknown` path is covered by `hasComposerBox`, which fails closed on nil
    /// under its own rule.
    func isKnownNonComposer(_ injector: TextInjecting) -> Bool {
        guard let viewport = injector.readViewport() else { return false }
        return Self.isKnownNonComposer(viewport)
    }

    func submit(
        _ text: String,
        into injector: TextInjecting,
        settle: @escaping (@escaping () -> Void) -> Void,
        stillWanted: @escaping @MainActor () -> Bool,
        onFinished: @escaping @MainActor (Bool) -> Void
    ) -> Bool {
        guard let viewport = injector.readViewport(),
              let bar = InputBar.read(fromViewport: viewport),
              bar.rows.count == 1
        else { return false }

        let before = bar.content
        injector.sendKillLine()
        // Claude Code needs a moment to repaint before the screen reflects the kill.
        settle {
            // A closure rather than the `InputBar.read(fromViewport:)` function reference:
            // the reader now takes a marker, and a defaulted parameter cannot be spelled as
            // a bare function reference.
            let after = injector.readViewport().flatMap { InputBar.read(fromViewport: $0) }?.content
            // **A changed, readable screen means a real draft was killed — but that CANNOT
            // decide whether we type.** An idle box shows Claude's rotating placeholder, which
            // the real screen reader returns as `before` content and which the kill clears, so
            // `after != before` fires on essentially every idle box. Treating that as "a draft
            // is here, defer" — as an earlier version did — refused to type into idle boxes and
            // broke 100% of sidebar renames. So always type the pending text (Claude queues it
            // if a turn is running); use the change ONLY to restore a draft we may owe back.
            //
            // The one thing we still never do is clobber a real draft: when the request was
            // superseded (or the tab closed / entry expired) mid-settle we do not type, but we
            // still yank a killed draft back rather than leave the box empty.
            let killedADraft = after != nil && after != before
            if stillWanted() {
                injector.sendText(text)
                // Committed now: the text is in the box, so Return goes out even if the
                // request is superseded while it waits. Leaving it typed and unsent is the bug.
                pressReturnOnceThePasteShows(text, into: injector, hopsLeft: Self.pasteWaitHops,
                                             settle: settle) {
                    // Restore a real draft AFTER the pending text was submitted, never before
                    // the Return, or the draft would be submitted with it. On an empty box or a
                    // placeholder this yanks whatever is in Claude's kill-ring — usually
                    // nothing, and harmless since nothing was submitted from it.
                    if killedADraft { injector.sendYank() }
                    onFinished(true)
                }
            } else {
                if killedADraft { injector.sendYank() }
                // **Reported, not merely returned from.** This method has already committed
                // to `true`, so `SessionStore.inject` has marked the tab mid-injection and is
                // waiting here to release it. Falling off the end of this branch — which is
                // what this used to do — left that mark set with no path left to clear it,
                // and the tab then refused every later rename and phone prompt for the life
                // of the process. `false` because nothing was submitted, which is also what
                // stops the caller retiring a pending entry that now holds a newer request.
                onFinished(false)
            }
        }
        return true
    }
}
