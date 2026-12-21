import XCTest
@testable import FlightDeck

/// `ClaudeTextChannel.isKnownNonComposer` — the veto is the ONLY thing standing between an
/// injection and a dialog. See `AgentTextChannel.isKnownNonComposer`'s doc comment: hook
/// lifecycle events answer "is this session booted and alive", never "what is on screen",
/// denying a permission prompt with Esc fires no hook at all, and claude raises select-list
/// dialogs of its own right after `Stop`. So this corpus is load-bearing, not illustrative —
/// a dialog capture this misses is a dialog Flight Deck will type into.
///
/// **Every named capture here is verbatim pty output** — see
/// `Fixtures/Claude/dialogs.captured.provenance.json`, whose whole premise is that lines may
/// be dropped but never edited. The two screens that are *not* captures are string literals
/// in this file, labelled where they appear, so nothing hand-authored can ever be mistaken
/// for a capture.
@MainActor
final class ClaudeDialogVetoTests: XCTestCase {
    private func viewport(_ name: String) throws -> String {
        try TimelineFixtureTests.text("\(name).captured", in: "Claude")
    }

    /// Most of these carry `Esc to cancel`, in lower case since claude 2.1.347. The two review screens,
    /// `question-two-review` and `question-typed-checkbox-review`, do not — their footer is
    /// `❯ 1. Submit answers` / `  2. Cancel`, caught only by the marker-plus-numbered-row rule. See `ClaudeTextChannel.hasNumberedMarkerRow`.
    /// Nor does `login-method` (claude 2.1.296's `/login` menu): it ends on its last row. Nor does
    /// `chrome-panel-346` (claude 2.1.346's framed `/chrome` panel), caught by
    /// `ScreenPromptReader.panel` alone.
    ///
    /// **Internal rather than private** so `ClaudeComposerDetectorTests` can hold the *other*
    /// predicate to the same screens — see its `testEveryDialogCaptureIsRefused`. One
    /// hand-written list, asserted twice: a dialog added here is covered by both gates at once,
    /// which is the whole reason the list is shared instead of copied.
    static let dialogs = [
        "permission-bash", "permission-write", "permission-write-60col", "permission-write-row2",
        "question-single", "question-single-247", "question-two", "question-two-answered",
        "question-two-review", "question-multi", "question-checkbox", "question-checkbox-toggled",
        "question-checkbox-submit-focused", "question-set-with-checkbox",
        "question-numbered-description", "question-preview",
        "workspace-trust",
        // claude 2.1.310's folder-trust screen, rows unnumbered — caught by `Esc to cancel` alone,
        // since the numbered-row rule has nothing to hold — `workspace-trust-310.captured.provenance.json`.
        "workspace-trust-310", "workspace-trust-310-yes-focused",
        // claude 2.1.347's, in a linked worktree: the footer is now all lower case, and still the
        // only thing that catches it — `workspace-trust-worktree-347.captured.provenance.json`.
        "workspace-trust-worktree-347", "workspace-trust-worktree-347-yes-focused",
        "workspace-trust-worktree-347-narrow",
        // claude 2.1.289, the "Type something" row — `typed-answers.captured.provenance.json`.
        "question-typed-focused", "question-typed-single", "question-typed-set",
        "question-typed-checkbox", "question-typed-checkbox-submit-focused",
        "question-typed-checkbox-review",
        // claude 2.1.296's first-run `/login` menu — `login.captured.provenance.json`.
        "login-method",
        // claude 2.1.296's usage-limit menu, opened as `/rate-limit-options` —
        // `rate-limit.captured.provenance.json`.
        "rate-limit-options",
        // claude 2.1.346's framed `/chrome` panel: no `Esc to cancel` and no numbered row, so
        // caught by the panel reading alone — `chrome-panel-346.captured.provenance.json`.
        "chrome-panel-346", "chrome-panel-menu-346",
    ]

    /// Screens that are neither a dialog the veto must catch nor a composer it must pass: claude's
    /// first-run theme picker and its paste-code screen, which draw no input box at all.
    ///
    /// **The footer/row veto does not catch them and does not need to** — the theme picker's
    /// rows are unnumbered and neither screen carries `Esc to cancel` — because injection also
    /// requires a composer box on screen (`isComposerBox`), and `testNoInputScreenIsAComposer`
    /// holds that gate to them. Listed here so a capture nobody classified cannot slip past
    /// `testTheCorpusSplitCoversEveryCapture`.
    private static let noInputScreens = ["login-theme-picker", "login-paste-code"]

    private static let composers = [
        "idle-empty-box", "busy-echo-only", "busy-draft-below-echo",
        "busy-queued-message", "busy-streaming-no-box", "busy-streaming-no-marker",
        // A lone question's answer just committed: the turn resumes with an empty box.
        "question-typed-single-committed", "question-single-committed-no-review",
        // One idle composer read two ways: as libghostty's whole-area read, which a stale
        // soft-wrap flag glued to its bottom rule, and as physical rows. Not a dialog either
        // way. `StaleSoftWrapViewportTests` is about the difference.
        "idle-stale-softwrap.ghostty-read", "idle-stale-softwrap.rows",
    ]

    /// **Every `*.captured.txt` in `Fixtures/Claude` must appear in one of the two lists
    /// above.** The lists are hand-written, so without this a capture added by a later task is
    /// classified by nobody and asserted by nothing — it simply does not appear, which reads
    /// exactly like passing. The corpus IS the proof for this predicate, so a screen nobody
    /// has decided about is a hole in it, not a neutral addition.
    func testTheCorpusSplitCoversEveryCapture() throws {
        let classified = Set(Self.dialogs + Self.composers + Self.noInputScreens)
        XCTAssertEqual(
            classified.count, Self.dialogs.count + Self.composers.count + Self.noInputScreens.count,
            "a name is listed in more than one of dialogs, composers and noInputScreens"
        )
        let onDisk = try Self.capturedNames(in: "Claude")
        XCTAssertEqual(
            onDisk.subtracting(classified).sorted(), [],
            "unclassified capture — decide whether it is a dialog or a composer and list it"
        )
        XCTAssertEqual(
            classified.subtracting(onDisk).sorted(), [],
            "listed capture that is no longer in Fixtures/Claude"
        )
    }

    /// The `*.captured.txt` basenames the test bundle actually holds for `directory`, with both
    /// extensions taken off so they read as the names the lists above use. Bundle-based rather
    /// than a filesystem path because `Fixtures/` is a copied folder reference — what shipped
    /// into the bundle is the only listing that can disagree with the lists.
    static func capturedNames(in directory: String) throws -> Set<String> {
        let urls = try XCTUnwrap(
            Bundle(for: ClaudeDialogVetoTests.self).urls(
                forResourcesWithExtension: "txt", subdirectory: "Fixtures/\(directory)"
            ),
            "Fixtures/\(directory) holds no .txt resources — did it reach the test bundle?"
        )
        return Set(
            urls.map { $0.deletingPathExtension().lastPathComponent }
                .filter { $0.hasSuffix(".captured") }
                .map { String($0.dropLast(".captured".count)) }
        )
    }

    /// The gate that actually protects a no-input screen: injection needs a composer box on screen,
    /// and neither first-run screen has one.
    func testNoInputScreenIsAComposer() throws {
        for name in Self.noInputScreens {
            XCTAssertFalse(
                ClaudeTextChannel.isComposerBox(try viewport(name)),
                "\(name) draws no input box — injection here must be refused by the composer gate"
            )
        }
    }

    /// The panel's hint in SCROLLBACK, above a live composer, must not veto: the veto reads the
    /// panel's whole frame, and a composer under the hint is the frame failing. Authored: a
    /// captured composer with the closed panel's last two lines pasted above it.
    func testAPanelHintLeftInScrollbackDoesNotVeto() throws {
        let rule = String(repeating: "─", count: 80)
        let screen = "  enter to select · esc to go back\n" + rule + "\n\n" + (try viewport("idle-empty-box"))
        XCTAssertNil(ScreenPromptReader.panel(inViewport: screen))
        XCTAssertFalse(ClaudeTextChannel.isKnownNonComposer(screen))
    }

    /// The same for the lower-case footer. A line that ends in the footer's words reads as one, so only
    /// the composer under it tells that it is text in the conversation. Authored, like the one above.
    func testALowerCaseFooterLeftInScrollbackDoesNotVeto() throws {
        let composer = try viewport("idle-empty-box")
        for line in [
            "  Sources/Dialog.swift:12:    /// enter to confirm · esc to cancel",
            "      14 +  enter to confirm · esc to cancel",
            "⏺ The trust screen now ends in enter to confirm · esc to cancel",
        ] {
            XCTAssertTrue(ClaudeTextChannel.isKnownNonComposer(line + "\n"), "reads as a footer by itself: \(line)")
            XCTAssertFalse(ClaudeTextChannel.isKnownNonComposer(line + "\n\n" + composer), line)
        }
    }

    /// Only the trust screen is captured from a claude that prints lower case. This holds every other
    /// captured dialog's layout to that rule, with nothing but the footer's casing changed.
    func testEveryCapturedFooterIsAlsoReadInLowerCase() throws {
        for name in Self.dialogs {
            let screen = try viewport(name)
            guard screen.contains(ClaudeTextChannel.dialogFooterToken) else { continue }
            let lower = screen.replacingOccurrences(of: ClaudeTextChannel.dialogFooterToken, with: "esc to cancel")
            XCTAssertTrue(ClaudeTextChannel.hasDialogFooter(lower), name)
        }
    }

    func testEveryDialogCaptureVetoes() throws {
        for name in Self.dialogs {
            XCTAssertTrue(
                ClaudeTextChannel.isKnownNonComposer(try viewport(name)),
                "\(name) must veto — an injection here lands in a dialog"
            )
        }
    }

    /// The whole point of allowing mid-turn injection is that claude queues it, so the three
    /// `busy-*` screens must pass as readily as the idle one. None of the six carries
    /// `Esc to cancel` in any casing, and none puts a numbered row at its `❯`.
    func testNoComposerCaptureVetoes() throws {
        for name in Self.composers {
            XCTAssertFalse(
                ClaudeTextChannel.isKnownNonComposer(try viewport(name)),
                "\(name) is a composer — vetoing it would refuse legitimate injection"
            )
        }
    }

    /// `question-two-review`'s confirmation step in isolation: no `Esc to cancel` anywhere in
    /// the screen, so it can only be caught by `hasNumberedMarkerRow`. Asserted separately
    /// because the loop above would still pass if the token rule started matching it for some
    /// unrelated reason, leaving the row rule untested by the corpus.
    func testTheReviewStepHasNoEscToCancelToken() throws {
        let screen = try viewport("question-two-review")
        XCTAssertFalse(screen.contains(ClaudeTextChannel.dialogFooterToken))
        XCTAssertTrue(ClaudeTextChannel.hasNumberedMarkerRow(screen))
    }

    /// The mirror of the assertion above, and the reason neither rule may be dropped for the
    /// other: `question-checkbox-submit-focused` puts the marker on the UNNUMBERED action row
    /// (`❯    Submit`), so no numbered row sits at its marker and only the footer token catches
    /// it. Between the two, each rule is the sole defence for at least one real screen.
    func testTheSubmitFocusedCheckboxScreenHasNoNumberedRowAtItsMarker() throws {
        let screen = try viewport("question-checkbox-submit-focused")
        XCTAssertFalse(ClaudeTextChannel.hasNumberedMarkerRow(screen))
        XCTAssertTrue(screen.contains(ClaudeTextChannel.dialogFooterToken))
    }

    /// A queued message's own echoed `❯` line, and the hint box's `❯` line beneath it, are
    /// both followed by prose — never a digit-dot row — so the marker-plus-numbered-row rule
    /// must not fire on either just because the screen happens to hold digits elsewhere (the
    /// truncated `⏺ 1. one` / `49. fern` / `50.` list sits under a DIFFERENT marker, `⏺`).
    func testAQueuedMessageWithNearbyDigitsDoesNotVeto() throws {
        let screen = try viewport("busy-queued-message")
        XCTAssertFalse(ClaudeTextChannel.hasNumberedMarkerRow(screen))
    }

    // MARK: - Screens written from observation, not captured

    /// **Authored from observation, NOT a fixture**, and deliberately not one: everything in
    /// `Fixtures/Claude/` is verbatim pty output under a checksum guard, so a hand-typed file
    /// in there would be a lie about its own provenance.
    ///
    /// This is the unprompted dialog claude raises right after `Stop`, seen on a PTY probe on
    /// 2026-09-19 — the screen that motivated this veto existing at all, because no hook
    /// announces it and the session looks idle underneath it. Transcribed from that probe by
    /// hand and therefore approximate in its spacing, which is why it proves nothing the
    /// captures do not: it carries BOTH recognised shapes. It is here to document *why* the
    /// veto exists, next to the corpus that proves *how* it decides.
    private static let unpromptedNudge = """
          Teach auto mode about your environment?

          Auto mode works better when it knows your environment. Takes about a minute.

        ❯ 1. Yes
          2. Not now
          3. Don't show again

          Enter to confirm · Esc to cancel
        """

    func testTheUnpromptedAutoModeNudgeVetoes() {
        XCTAssertTrue(ClaudeTextChannel.isKnownNonComposer(Self.unpromptedNudge))
        // Both shapes, stated separately so a regression in either is legible here.
        XCTAssertTrue(Self.unpromptedNudge.contains(ClaudeTextChannel.dialogFooterToken))
        XCTAssertTrue(ClaudeTextChannel.hasNumberedMarkerRow(Self.unpromptedNudge))
    }

    /// Synthetic, and **it stands for no claude capture** — no screen in `Fixtures/Claude`
    /// carries `esc to interrupt` at all; codex's `tui-working` is the corpus's only
    /// occurrence. It is here so both channels are held to the same invariant rather than
    /// letting claude's drift: **a screen whose only esc-text is an interrupt hint must not
    /// veto**, because a running turn is exactly when injection must stay allowed, claude
    /// queueing what it receives. Codex's twin, `testEscToInterruptIsNeitherDialogToken`,
    /// pins it against a real capture.
    ///
    /// It does not pin the casing: `esc to interrupt` does not contain `esc to cancel` in any.
    /// `testALowerCaseFooterVetoesButProseAboutOneDoesNot` does.
    func testEscToInterruptDoesNotMatchTheFooterToken() {
        XCTAssertFalse(ClaudeTextChannel.isKnownNonComposer("  esc to interrupt\n"))
    }

    /// The linked-worktree trust screens of 2.1.347 have no other shape that vetoes. The second half is
    /// authored: a captured composer with a line of prose above it.
    func testALowerCaseFooterVetoesButProseAboutOneDoesNot() throws {
        let trust = try viewport("workspace-trust-worktree-347")
        XCTAssertFalse(trust.contains(ClaudeTextChannel.dialogFooterToken))
        XCTAssertFalse(ClaudeTextChannel.hasNumberedMarkerRow(trust))
        XCTAssertTrue(ClaudeTextChannel.isKnownNonComposer(trust))

        let prose = "⏺ codex draws `Press enter to confirm or esc to cancel` under its approvals.\n\n"
        XCTAssertFalse(ClaudeTextChannel.isKnownNonComposer(prose + (try viewport("idle-empty-box"))))
    }

    // MARK: - Through the injector

    func testIsKnownNonComposerReadsTheInjectorsViewport() throws {
        let injector = SpyInjector()
        injector.viewportOverride = try viewport("permission-bash")
        XCTAssertTrue(ClaudeTextChannel().isKnownNonComposer(injector))
    }

    /// Unreadable screen means no veto, not a veto — the fail-open direction. A read failure
    /// that vetoed would look exactly like a dialog and silently drop the message.
    func testIsKnownNonComposerRefusesWhenTheScreenCannotBeRead() {
        let injector = SpyInjector()
        injector.viewportIsReadable = false
        XCTAssertFalse(ClaudeTextChannel().isKnownNonComposer(injector))
    }

    func testAnIdleComposerThroughTheInjectorDoesNotVeto() throws {
        let injector = SpyInjector()
        injector.viewportOverride = try viewport("idle-empty-box")
        XCTAssertFalse(ClaudeTextChannel().isKnownNonComposer(injector))
    }
}
