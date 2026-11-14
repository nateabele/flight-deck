import XCTest
@testable import FleetKit

/// A long name carries less weight than a short one.
///
/// The failure this prevents: a codex or OpenCode conversation has no title, so the index
/// names it after its whole first prompt. An 863-character smoke-test prompt contains the
/// letters of almost any query in order, and "session-history" in it made `history` a word-start
/// match. Those rows ranked above every transcript hit, so searching for a real conversation
/// returned a screen of "This is a smoke test…" first.
final class NameDilutionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private let smokeName = "This is a smoke test. Do not edit any files. Answer items 1-5, "
        + "numbered, in under 35 lines total. 1. Following the session-history skill, search"

    private func closed(_ name: String, id: String) -> NameCandidate {
        NameCandidate(
            id: "conversation:\(id)", kind: .conversation(id), name: name,
            projectPath: "/w/flight-deck", projectName: "flight-deck",
            lastActivity: .distantPast, conversationID: id
        )
    }

    private func hit(_ conversation: String, snippet: String) -> TranscriptHit {
        TranscriptHit(
            rowID: 1, conversationID: conversation, projectPath: "/w/quarry",
            conversationName: "Design", snippet: snippet, timestamp: now, offset: 0,
            agent: "claude", provenance: nil, workingDirectory: "", transcriptPath: ""
        )
    }

    // MARK: - NameMatcher

    func testAWordStartMatchInALongNameIsDiluted() throws {
        let match = try XCTUnwrap(NameMatcher.score(smokeName, against: "history"))
        XCTAssertEqual(match.tier, .prefix)
        XCTAssertTrue(match.isDiluted)
    }

    func testAFuzzyMatchInALongNameIsDiluted() throws {
        let match = try XCTUnwrap(NameMatcher.score(smokeName, against: "smoke files"))
        XCTAssertTrue(match.isDiluted)
    }

    /// Titles people and agents give sessions sit under 60 characters; matches in them are
    /// full weight, whatever the query length.
    func testATitleLengthNameIsNotDiluted() throws {
        let title = "Fix the unread dot marking every session at launch"  // 50
        XCTAssertFalse(try XCTUnwrap(NameMatcher.score(title, against: "dot")).isDiluted)
        XCTAssertFalse(try XCTUnwrap(NameMatcher.score(title, against: "fix")).isDiluted)
    }

    /// A query that accounts for a good share of a long name is evidence the user means it.
    func testAQueryCoveringAQuarterOfALongNameIsNotDiluted() throws {
        let name = String(repeating: "x", count: 50) + " the long tail of a pasted prompt"  // 83
        let query = "the long tail of a pasted"  // 25, 83 <= 4 * 25
        XCTAssertFalse(try XCTUnwrap(NameMatcher.score(name, against: query)).isDiluted)
    }

    func testAnExactMatchIsNeverDiluted() throws {
        XCTAssertFalse(try XCTUnwrap(NameMatcher.score(smokeName, against: smokeName)).isDiluted)
    }

    // MARK: - SearchRanker

    /// The headline: transcript evidence of the words outranks a long name that merely
    /// contains them.
    func testADilutedNameRanksBelowTranscriptHits() {
        let results = SearchRanker.rank(
            names: [closed(smokeName, id: "smoke")],
            query: "history",
            transcripts: [hit("design", snippet: "why doesn't the history panel show up")]
        )
        XCTAssertEqual(results.map(\.conversationID), ["design", "smoke"])
    }

    /// Full-weight names still beat transcripts — the hard rule is unchanged for them.
    func testAFullWeightNameStillRanksAboveTranscriptHits() {
        let results = SearchRanker.rank(
            names: [closed("History drawer", id: "drawer"), closed(smokeName, id: "smoke")],
            query: "history",
            transcripts: [hit("design", snippet: "the history panel")]
        )
        XCTAssertEqual(results.map(\.conversationID), ["drawer", "design", "smoke"])
    }

    /// Diluted rows wait for the transcript search, so they appear in the same update as
    /// the hits that rank above them. Shown early, they would sit at the top and then be
    /// pushed down when the hits land, under a user already reaching for Return.
    func testDilutedNamesAreWithheldUntilTranscriptsSettle() {
        let names = [closed("History drawer", id: "drawer"), closed(smokeName, id: "smoke")]
        let pending = SearchRanker.rank(
            names: names, query: "history", transcripts: [], transcriptsSettled: false
        )
        XCTAssertEqual(pending.map(\.conversationID), ["drawer"])

        let settled = SearchRanker.rank(
            names: names, query: "history", transcripts: [], transcriptsSettled: true
        )
        XCTAssertEqual(settled.map(\.conversationID), ["drawer", "smoke"])
    }
}
