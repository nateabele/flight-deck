import FleetKit
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Bare file paths in prose, linked only once the Mac confirms them (`FilePathLinks`,
/// `FilePathIndex`). The Mac half is `FileReadService.resolve`, already covered on macOS; here
/// it is a fake that answers from a fixed set of files.
@MainActor
final class FilePathLinksTests: XCTestCase {

    // MARK: Which tokens are candidates

    private func paths(_ text: String) -> [String] {
        FilePathLinks.candidates(in: text).map { candidate in
            candidate.link.path + (candidate.link.line.map { ":\($0)" } ?? "") + (candidate.codeSpan ? " (code)" : "")
        }
    }

    func testRelativeAbsoluteAndHomePathsAreCandidates() {
        XCTAssertEqual(
            paths("Read docs/MOBILE.md, then /Users/me/plan.md and ~/notes/todo.txt."),
            ["docs/MOBILE.md", "/Users/me/plan.md", "~/notes/todo.txt"]
        )
    }

    func testABareFileNameAndAnImageAreCandidates() {
        XCTAssertEqual(paths("See README.md and shot.png"), ["README.md", "shot.png"])
    }

    func testALineSuffixIsKeptAsTheLine() {
        XCTAssertEqual(paths("at Sources/Foo.swift:42: the bug"), ["Sources/Foo.swift:42"])
        XCTAssertEqual(paths("see Sources/Foo.swift#L10-L20"), ["Sources/Foo.swift:10"])
    }

    func testACodeSpanThatIsExactlyAPathIsACandidate() {
        XCTAssertEqual(paths("Edited `docs/MOBILE.md` and `Foo.swift:7`."), ["docs/MOBILE.md (code)", "Foo.swift:7 (code)"])
    }

    func testAPathThroughADotFolderIsACandidate() {
        XCTAssertEqual(
            paths("Open `/Users/me/app/.design-scratch/flow.html`, then .claude/plans/x.md or ~/.config/fish/config.fish"),
            ["/Users/me/app/.design-scratch/flow.html (code)", ".claude/plans/x.md", "~/.config/fish/config.fish"]
        )
    }

    func testACodeSpanHoldingACommandIsNot() {
        XCTAssertEqual(paths("Run `cat docs/MOBILE.md` first"), [])
    }

    func testAFencedBlockIsNot() {
        XCTAssertEqual(paths("- one\n```\nopen docs/MOBILE.md\n```\n- two docs/HANDOFF.md"), ["docs/HANDOFF.md"])
    }

    func testAMarkdownLinkAndAWebAddressAreNot() {
        XCTAssertEqual(paths("[the doc](docs/MOBILE.md) and http://m5.local:8731/page.html"), [])
        XCTAssertEqual(paths("<docs/MOBILE.md>"), [])
    }

    func testAFileThePhoneCannotShowIsNot() {
        XCTAssertEqual(paths("built dist/app.zip and v0.3.3 at example.com"), [])
    }

    func testARustPathIsAPathNotASerbianDomain() {
        XCTAssertEqual(paths("see src/lib.rs"), ["src/lib.rs"])
        XCTAssertTrue(URLLinkDetection.matches(in: "see src/lib.rs").isEmpty, "not http://lib.rs")
    }

    // MARK: The rewrite

    private func rewrite(_ text: String, existing: [String: String]) -> String {
        FilePathLinks.rewrite(text, candidates: FilePathLinks.candidates(in: text)) { existing[$0.path] }
    }

    func testAConfirmedPathBecomesAFileLinkAndAnUnconfirmedOneStaysText() {
        let out = rewrite("Read docs/MOBILE.md and docs/GONE.md.", existing: ["docs/MOBILE.md": "/r/docs/MOBILE.md"])
        XCTAssertEqual(out, "Read [docs/MOBILE.md](file:///r/docs/MOBILE.md) and docs/GONE.md.")
    }

    func testACodeSpanStaysCodeInsideTheLinkAndTheLineRidesTheFragment() {
        let out = rewrite("Edited `Foo.swift:42`.", existing: ["Foo.swift": "/r/Foo.swift"])
        XCTAssertEqual(out, "Edited [`Foo.swift:42`](file:///r/Foo.swift#L42).")
    }

    func testUnderscoresAndSpacesCannotBreakTheLink() {
        let out = rewrite("see pkg/__init__.py", existing: ["pkg/__init__.py": "/r/my dir (1)/__init__.py"])
        XCTAssertEqual(out, #"see [pkg/\_\_init\_\_.py](file:///r/my%20dir%20%281%29/__init__.py)"#)
    }

    func testTheRewrittenLinkRendersAsOneFileLinkTheRouterAccepts() {
        let out = rewrite("Edited `Foo.swift:42` and docs/MOBILE.md.", existing: [
            "Foo.swift": "/r/Foo.swift", "docs/MOBILE.md": "/r/docs/MOBILE.md",
        ])
        let attributed = TimelineProseText.attributed(out)
        var links: [LocalFileLink] = []
        attributed.enumerateAttribute(.link, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
            if let url = value as? URL, let link = LocalFileLink(url) { links.append(link) }
        }
        XCTAssertEqual(links.map(\.path), ["/r/Foo.swift", "/r/docs/MOBILE.md"])
        XCTAssertEqual(links.map(\.line), [42, nil])
        XCTAssertEqual(attributed.string, "Edited Foo.swift:42 and docs/MOBILE.md.", "the reader sees the text as written")
    }

    // MARK: The index

    func testAPathIsAskedAboutOnceWithAZeroByteReadAndLinkedWhenFound() async {
        let reader = FakeReader(files: ["docs/MOBILE.md": "/r/docs/MOBILE.md"])
        let index = FilePathIndex(session: UUID(), reader: reader)
        let text = "Read docs/MOBILE.md now."

        XCTAssertEqual(index.linking(text), text, "not linked before the Mac has answered")
        XCTAssertEqual(index.linking(text), text)
        await settle()
        XCTAssertEqual(reader.requests.map(\.path), ["docs/MOBILE.md"], "asked once, however often it is drawn")
        XCTAssertEqual(reader.requests.map(\.limit), [0], "a probe reads no bytes")

        reader.answerAll()
        await settle(0.25)
        XCTAssertEqual(index.linking(text), "Read [docs/MOBILE.md](file:///r/docs/MOBILE.md) now.")
        XCTAssertEqual(index.probeCount, 1)
    }

    func testAMissingFileStaysTextAndIsNotAskedAgainAtOnce() async {
        let reader = FakeReader(files: [:])
        let index = FilePathIndex(session: UUID(), reader: reader)
        _ = index.linking("see docs/GONE.md")
        await settle()
        reader.answerAll()
        await settle(0.25)
        XCTAssertEqual(index.linking("see docs/GONE.md"), "see docs/GONE.md")
        await settle()
        XCTAssertEqual(reader.requests.count, 1)
    }

    func testNoMoreThanFourProbesAreInFlight() async {
        let reader = FakeReader(files: [:])
        let index = FilePathIndex(session: UUID(), reader: reader)
        _ = index.linking((1...10).map { "f\($0).md" }.joined(separator: " "))
        await settle()
        XCTAssertEqual(reader.pending.count, FilePathIndex.maxInFlight)
        reader.answerAll()
        await settle()
        XCTAssertEqual(reader.pending.count, FilePathIndex.maxInFlight)
        XCTAssertEqual(reader.requests.count, 8)
    }

    func testTextWithNoPathNeverObservesTheIndex() {
        let index = FilePathIndex(session: UUID(), reader: FakeReader(files: [:]))
        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking {
            _ = index.linking("Plain prose, nothing to link: version 0.3.3 at http://m5.local:8731/x.html.")
        } onChange: { flag.fired = true }
        index.forceRevisionForTesting()
        XCTAssertFalse(flag.fired, "a row with no path must not re-render when a path elsewhere resolves")
    }

    // MARK: Cost

    /// The scan runs once per distinct message (memoized), on the main thread, so its cost is
    /// what a long conversation's first render pays. A 2,000-character reply with paths, code
    /// spans, links and URLs: 200 distinct messages scanned well under a frame each.
    func testScanningALongReplyIsCheap() {
        let paragraph = "Changed `Sources/FlightDeckMobile/FilePathLinks.swift` and docs/MOBILE.md:42, "
            + "see [the plan](docs/plans/x.md) and http://m5.local:8731/page.html. Version 0.3.3 of Node.js; "
            + "run `./scripts/test-ios.sh` then open ~/notes/todo.txt or /Users/me/shot.png.\n\n"
        let messages = (0..<200).map { "\($0) " + String(repeating: paragraph, count: 8) }
        let start = DispatchTime.now().uptimeNanoseconds
        var total = 0
        for message in messages { total += FilePathLinks.candidates(in: message).count }
        let perMessageMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 / Double(messages.count)
        print("[perf] FilePathLinks.candidates \(String(format: "%.3f", perMessageMs)) ms per \(messages[0].utf16.count)-char message, \(total) candidates")
        // Six per paragraph: the two code spans, `docs/MOBILE.md:42`, `Node.js` (a shape the
        // Mac will answer `not_found` for), `~/notes/todo.txt` and `/Users/me/shot.png`.
        XCTAssertEqual(total, 200 * 8 * 6)
        XCTAssertLessThan(perMessageMs, 4)
    }

    // MARK: Helpers

    private func settle(_ seconds: Double = 0.02) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    private final class FakeReader: FileReading {
        struct Request { let path: String; let limit: Int }
        let files: [String: String]
        var requests: [Request] = []
        var pending: [(String, (Result<WireFileChunk, FleetRequestError>) -> Void)] = []

        init(files: [String: String]) { self.files = files }

        func readFile(
            session: UUID, path: String, offset: Int64, limit: Int, maxPixel: Int?,
            then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void
        ) {
            requests.append(Request(path: path, limit: limit))
            pending.append((path, completion))
        }

        func answerAll() {
            let answering = pending
            pending.removeAll()
            for (path, completion) in answering {
                if let absolute = files[path] {
                    completion(.success(WireFileChunk(path: absolute, size: 10, offset: 0, data: Data())))
                } else {
                    completion(.failure(.server(code: "not_found")))
                }
            }
        }
    }
}
