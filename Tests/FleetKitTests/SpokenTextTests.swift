import XCTest
@testable import FleetKit

final class SpokenTextTests: XCTestCase {
    // MARK: clean, one test per rule in spec 6.3

    func testDropsFencedCode() {
        let md = "Before.\n```swift\nlet x = 1\n```\nAfter."
        XCTAssertEqual(SpokenText.clean(md), "Before. After.")
        XCTAssertEqual(SpokenText.clean("Only.\n```\nunterminated"), "Only.")
    }

    /// The phone says "<title> replied with code. It's on screen." when this is empty.
    func testCodeOnlyReplyCleansToEmpty() {
        XCTAssertEqual(SpokenText.clean("```swift\nlet x = 1\n```"), "")
        XCTAssertEqual(SpokenText.clean("\n  ```\nls\n```\n \n"), "")
    }

    func testInlineCodeBecomesItsWords() {
        XCTAssertEqual(SpokenText.clean("Run `git push` now"), "Run git push now")
    }

    func testStripsEmphasisHeadersBulletsPipes() {
        let md = "## Title\n- **bold** item\n* *soft* item\n| a | b |\n|---|---|\n| 1 | 2 |"
        XCTAssertEqual(SpokenText.clean(md), "Title bold item soft item a b 1 2")
    }

    func testLinksBecomeTheirText() {
        XCTAssertEqual(SpokenText.clean("See [the spec](https://example.com/a/b/c) here"), "See the spec here")
    }

    func testPathsShortenToLastTwoComponents() {
        XCTAssertEqual(
            SpokenText.clean("Edit /Users/example/Projects/x/Sources/Foo.swift please"),
            "Edit Sources/Foo.swift please")
        XCTAssertEqual(SpokenText.clean("In `~/a/b/c.txt`."), "In b/c.txt.")
        // Short paths, prose slashes and URLs are untouched.
        XCTAssertEqual(SpokenText.clean("Use and/or /tmp/x or Sources/Foo.swift"), "Use and/or /tmp/x or Sources/Foo.swift")
        XCTAssertEqual(SpokenText.clean("Visit https://example.com/a/b/c"), "Visit https://example.com/a/b/c")
    }

    func testHexIdsSpokenGenerically() {
        XCTAssertEqual(SpokenText.clean("Fixed in 9af543c03."), "Fixed in a commit.")
        XCTAssertEqual(
            SpokenText.clean("Tab 3F2504E0-4F89-41D3-9A0C-0305E82C3301 closed"), "Tab an id closed")
        // All-letter words and plain numbers are not ids.
        XCTAssertEqual(SpokenText.clean("It added a facade, deadbeef, 12345678"), "It added a facade, deadbeef, 12345678")
    }

    func testFlattensWhitespace() {
        XCTAssertEqual(SpokenText.clean("  one\n\n two\t\tthree  \n"), "one two three")
    }

    // MARK: Fixtures: assistant replies in the shape agents write, paths scrubbed

    func testRealReplyWithCodeAndPaths() {
        let md = """
        ## Done

        I moved the **idle timer** logic into `VoiceSession` and updated \
        `/Users/example/Projects/app/Sources/FlightDeckMobile/Voice/VoiceSession.swift`.

        ```swift
        UIApplication.shared.isIdleTimerDisabled = true
        ```

        - Tests pass in commit 6b66f6b37.
        - See [the spec](docs/superpowers/specs/2026-11-11-phone-voice-mode-design.md) for the rest.
        """
        XCTAssertEqual(
            SpokenText.clean(md),
            "Done I moved the idle timer logic into VoiceSession and updated Voice/VoiceSession.swift. "
                + "Tests pass in commit a commit. See the spec for the rest.")
    }

    func testRealReplyWithTable() {
        let md = """
        Here is where it stands:

        | Part | State |
        |------|-------|
        | `SpokenText` | **done** |
        | `Announcer` | pending |

        Run `FD_TEST_FILTER=SpokenTextTests ./scripts/test-logic.sh` from /Users/example/work/flight-deck.
        """
        XCTAssertEqual(
            SpokenText.clean(md),
            "Here is where it stands: Part State SpokenText done Announcer pending "
                + "Run FD_TEST_FILTER=SpokenTextTests ./scripts/test-logic.sh from work/flight-deck.")
    }

    // MARK: brief and chunks

    func testBriefCutsAtTwoSentences() {
        let r = SpokenText.brief("One. Two! Three? Four.")
        XCTAssertEqual(r.text, "One. Two!")
        XCTAssertTrue(r.truncated)
    }

    func testBriefCutsAtFortyWords() {
        let long = (1...60).map { "w\($0)" }.joined(separator: " ") + "."
        let r = SpokenText.brief(long)
        XCTAssertEqual(r.text.split(separator: " ").count, 40)
        XCTAssertTrue(r.truncated)
    }

    func testBriefReportsNotTruncatedForShortText() {
        let r = SpokenText.brief("All done. Nothing else.")
        XCTAssertEqual(r.text, "All done. Nothing else.")
        XCTAssertFalse(r.truncated)
        XCTAssertEqual(SpokenText.brief("").text, "")
    }

    func testChunksSplitAtSentenceEnds() {
        let s1 = (1...30).map { "a\($0)" }.joined(separator: " ") + "."
        let s2 = (1...30).map { "b\($0)" }.joined(separator: " ") + "."
        XCTAssertEqual(SpokenText.chunks(s1 + " " + s2), [s1, s2])
        XCTAssertEqual(SpokenText.chunks("Short. Also short."), ["Short. Also short."])
        XCTAssertEqual(SpokenText.chunks(""), [])
    }

    func testChunksSplitAnOverlongSentenceByWords() {
        let long = (1...90).map { "w\($0)" }.joined(separator: " ") + "."
        let c = SpokenText.chunks(long)
        XCTAssertEqual(c.map { $0.split(separator: " ").count }, [40, 40, 10])
    }

    // MARK: helpers

    func testShortTitleFallbacks() {
        XCTAssertEqual(SpokenText.shortTitle("flight-deck seed work on voice mode"), "flight-deck seed work on")
        XCTAssertEqual(SpokenText.shortTitle("  two   words "), "two words")
        XCTAssertEqual(SpokenText.shortTitle(""), "A session")
        XCTAssertEqual(SpokenText.shortTitle("  \n "), "A session")
        XCTAssertEqual(SpokenText.shortTitle("🚀"), "A session")
        XCTAssertEqual(SpokenText.shortTitle("🚀 ✨"), "A session")
        XCTAssertEqual(SpokenText.shortTitle("🚀 Seed repo work today now"), "Seed repo work today")
    }

    private func item(_ n: Int, _ kind: TimelineItem.Kind, _ text: String) -> TimelineItem {
        TimelineItem(id: "\(n)#0", kind: kind, status: .complete, body: .init(text: text))
    }

    /// Spec §6.2: the last assistant text item of the turn. The narration before it ("I'll
    /// check the tests.") is not the reply.
    func testLastReplyTakesOnlyTheLastAssistantTextAfterLastUserTurn() {
        let items = [
            item(1, .userTurn, "old"), item(2, .assistantText, "old answer"),
            item(3, .userTurn, "new"), item(4, .assistantText, "I'll check the tests."),
            item(5, .toolCall, "{}"), item(6, .assistantText, "They pass."),
            item(7, .assistantText, "  \n"),
        ]
        XCTAssertEqual(SpokenText.lastReply(in: items), "They pass.")
    }

    func testLastReplyIgnoresTextBeforeTheLastUserTurn() {
        let items = [item(1, .assistantText, "old answer"), item(2, .userTurn, "new"), item(3, .toolCall, "{}")]
        XCTAssertNil(SpokenText.lastReply(in: items))
    }

    func testBriefAndRestContinuesWhereTheBriefStopped() {
        let r = SpokenText.briefAndRest("One. Two. Three. Four.")
        XCTAssertEqual(r.brief, "One. Two.")
        XCTAssertEqual(r.rest, ["Three. Four."])
        let short = SpokenText.briefAndRest("Only one.")
        XCTAssertEqual(short.brief, "Only one.")
        XCTAssertEqual(short.rest, [])
        XCTAssertEqual(SpokenText.wordCount("a b  c"), 3)
    }

    /// Numbered-list markers would otherwise read as one-word sentences ("1.") and eat brief slots.
    func testStripsNumberedListMarkers() {
        let md = "Steps:\n1. Build it.\n2) Ship it.\n  10. Tell them.\nVersion 2. is fine."
        XCTAssertEqual(SpokenText.clean(md), "Steps: Build it. Ship it. Tell them. Version 2. is fine.")
        XCTAssertEqual(SpokenText.brief(SpokenText.clean("1. Build it.\n2. Ship it.\n3. Tell them.")).text,
                       "Build it. Ship it.")
    }

    func testLastReplyNilWhenOnlyToolCalls() {
        let items = [item(1, .userTurn, "go"), item(2, .toolCall, "{}"), item(3, .toolResult, "ok")]
        XCTAssertNil(SpokenText.lastReply(in: items))
        XCTAssertNil(SpokenText.lastReply(in: []))
    }

    func testPlanTitleFromFirstHeading() {
        XCTAssertEqual(SpokenText.planTitle("Intro\n\n# **Ship** the thing\n## Later"), "Ship the thing")
        XCTAssertEqual(SpokenText.planTitle("no heading here"), "a plan")
        XCTAssertEqual(SpokenText.planTitle(nil), "a plan")
    }

    // MARK: planChunks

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

    /// A `#` or `|` line inside a fence is code. An unterminated fence runs to the end.
    func testPlanChunksTreatFencedHashAndPipeLinesAsCode() {
        let plan = "Before.\n\n```sh\n# not a heading\n| not | a row |\n```\nAfter.\n\n```\n# cut off"
        XCTAssertEqual(SpokenText.planChunks(plan).joined(separator: " "),
            "Before. There's a code example on screen. After. There's a code example on screen.")
    }

    /// A wrapped paragraph is one sentence, and so is a list item wrapped over lines.
    func testPlanChunksJoinWrappedLines() {
        let plan = "First half of a\nsentence that wraps\n\n1. A numbered item\n   that wraps too\n2. Next"
        XCTAssertEqual(SpokenText.planChunks(plan).joined(separator: " "),
            "First half of a sentence that wraps. A numbered item that wraps too. Next.")
    }

    func testPlanChunksKeepAnExistingEndMarkAndSwapATrailingColon() {
        XCTAssertEqual(SpokenText.planChunks("## Why?\nSteps:\n- one").joined(separator: " "), "Why? Steps. one.")
    }

    func testPlanChunksSplitALongPlanIntoChunks() {
        let plan = (1...30).map { "- Item number \($0) is here" }.joined(separator: "\n")
        let chunks = SpokenText.planChunks(plan)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { SpokenText.wordCount($0) <= 40 })
        XCTAssertTrue(chunks[0].hasPrefix("Item number 1 is here."))
    }

    func testPlanChunksOfNothingAreEmpty() {
        XCTAssertEqual(SpokenText.planChunks(""), [])
        XCTAssertEqual(SpokenText.planChunks("\n---\n\n"), [])
    }

    /// A one-line ```code``` is inline code, not a fence: it must not swallow the plan.
    func testPlanChunksSingleLineTripleBacktickDoesNotSwallowThePlan() {
        let spoken = SpokenText.planChunks("Before.\n\n```let x = 1```\n\nAfter that, ship it.\n- Last step").joined(separator: " ")
        XCTAssertTrue(spoken.contains("After that, ship it."), spoken)
        XCTAssertTrue(spoken.contains("Last step."), spoken)
        XCTAssertFalse(spoken.contains(SpokenText.codeExampleLine), spoken)
    }

    /// A fence closes with its own marker: ``` inside ~~~ is code, and so is a shorter run.
    func testPlanChunksFenceClosesOnlyWithItsOwnMarker() {
        let tilde = "Before.\n\n~~~\n```\nstill code\n~~~\nAfter."
        XCTAssertEqual(SpokenText.planChunks(tilde).joined(separator: " "),
            "Before. There's a code example on screen. After.")
        let long = "Before.\n\n````\n```\nstill code\n````\nAfter."
        XCTAssertEqual(SpokenText.planChunks(long).joined(separator: " "),
            "Before. There's a code example on screen. After.")
    }

    /// A fence can open on a list item's own line. Read as text, its closing line would open a
    /// fence of its own and swallow the rest of the plan.
    func testPlanChunksFenceOpeningOnAListItem() {
        for marker in ["-", "*", "1.", "- 2)"] {
            let plan = "Before.\n\n\(marker) ```sh\n  # code\n  ```\n- After that, ship it."
            XCTAssertEqual(SpokenText.planChunks(plan).joined(separator: " "),
                "Before. There's a code example on screen. After that, ship it.", marker)
        }
    }

    /// Inside a quote every line of the fence, its closing one included, carries the `>`.
    func testPlanChunksFenceOpeningOnAQuotedLine() {
        for lead in ["> ", ">", "> > ", "- > "] {
            let rest = lead.replacingOccurrences(of: "-", with: " ")
            let plan = "Before.\n\n\(lead)```sh\n\(rest)# code\n\(rest)```\n\nAfter that, ship it."
            XCTAssertEqual(SpokenText.planChunks(plan).joined(separator: " "),
                "Before. There's a code example on screen. After that, ship it.", lead)
        }
        XCTAssertEqual(SpokenText.planChunks("> - ```sh\n>   make\n>   ```\n> Then rest.").joined(separator: " "),
            "There's a code example on screen. Then rest.")
    }

    /// A quote that ends takes its unclosed fence with it.
    func testPlanChunksUnclosedQuotedFenceEndsWithTheQuote() {
        XCTAssertEqual(SpokenText.planChunks("> ```\n> make\n\nAfter that, ship it.").joined(separator: " "),
            "There's a code example on screen. After that, ship it.")
    }

    /// Inline code on an item or a quoted line is still not a fence.
    func testPlanChunksInlineTripleBacktickOnAnItemIsNotAFence() {
        let spoken = SpokenText.planChunks("- ```make```\n> ```test```\n\nShip it.").joined(separator: " ")
        XCTAssertTrue(spoken.contains("Ship it."), spoken)
        XCTAssertFalse(spoken.contains(SpokenText.codeExampleLine), spoken)
    }

    /// A sentence closed inside quotes or brackets is already ended: no extra full stop.
    func testPlanChunksAddNoStopAfterAClosingQuoteOrBracket() {
        let plan = "He said \"done.\"\n\nIs it ready?)\n\nAnd \"why?\"\n\nNo mark\n"
        XCTAssertEqual(SpokenText.planChunks(plan).joined(separator: " "),
            "He said \"done.\" Is it ready?) And \"why?\" No mark.")
    }
}
