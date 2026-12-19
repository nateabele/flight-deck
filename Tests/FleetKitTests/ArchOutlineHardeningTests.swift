import XCTest
@testable import FleetKit

/// Review A findings against the outline parser: deep nesting (A1), changed-type splitting (A2),
/// a linear-time signature fold (A6) and the filter query (A12).
final class ArchOutlineHardeningTests: XCTestCase {
    typealias Entry = ArchOutline.Entry

    private func parse(_ s: String) -> ArchOutline { ArchOutline.parse(s) }

    private func member(_ line: String) throws -> Entry {
        let o = parse("a.mts\n  * interface I\n    \(line)")
        return try XCTUnwrap(o.roots.first?.children.first?.children.first)
    }

    // MARK: - A1: nesting is capped, and every walk is safe at the cap

    private func depth(_ es: [Entry]) -> Int { es.map { 1 + depth($0.contents) }.max() ?? 0 }
    private func count(_ es: [Entry]) -> Int { es.reduce(0) { $0 + 1 + count($1.contents) } }

    func testNestingIsCappedAt64AndNoLineIsLost() {
        var body = "a.mts\n"
        for i in 1...200 { body += String(repeating: " ", count: i) + "+ func f\(i)()\n" }
        let o = parse(body)
        XCTAssertEqual(depth(o.roots), ArchOutline.maxDepth)
        XCTAssertEqual(count(o.roots), 201)
        XCTAssertEqual(o.keys.count, 201)
    }

    func testALineBeyondTheCapIsAChildOfTheDeepestOpenEntry() {
        var body = ""
        for i in 0..<70 { body += String(repeating: " ", count: i) + "n\(i)\n" }
        let o = parse(body)
        var e = o.roots[0]
        for _ in 1..<(ArchOutline.maxDepth - 1) { e = e.children[0] }
        XCTAssertEqual(e.text, "n\(ArchOutline.maxDepth - 2)")
        XCTAssertEqual(e.children.count, 7, "the lines that would be deeper attach here, in order")
        XCTAssertEqual(e.children.map(\.text).first, "n\(ArchOutline.maxDepth - 1)")
    }

    private final class Box: @unchecked Sendable { var failure: String?; var done = false }

    /// A 2,000-level block, on a thread with a 512 KB stack (what Swift concurrency's pool gives).
    func testA2000LevelBlockParsesAndWalksOnA512KBThread() {
        var body = "a.mts\n"
        for i in 1...2000 { body += String(repeating: "\t", count: i) + "+ func f\(i)(x) \u{2014} c\n" }
        let box = Box()
        let finished = expectation(description: "walks")
        let thread = Thread { [body] in
            let o = ArchOutline.parse(body)
            let all = o.visibility(.init())
            let hit = o.visibility(.init(query: "f1999", marks: [.added], scope: ["a.mts"]))
            let copy = o
            if o != copy { box.failure = "not equal" }
            if o.expandableIDs.isEmpty { box.failure = "no ids" }
            if o.entry(id: 1999) == nil { box.failure = "entry(id:)" }
            if all.tally != o.counts { box.failure = "tally" }
            if hit.isEmpty { box.failure = "filter found nothing" }
            if o.keys.count != 2001 { box.failure = "keys \(o.keys.count)" }
            box.done = true
            finished.fulfill()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        wait(for: [finished], timeout: 60)
        XCTAssertTrue(box.done)
        XCTAssertNil(box.failure)
    }

    // MARK: - A2: a changed type splits at the first colon, and a function type is not a change

    func testATypeChangeSplitsAtTheFirstColon() throws {
        let e = try member("* opts: { a: number } \u{2192} { a: string }")
        XCTAssertEqual(e.typeChange, ArchOutline.TypeChange(prefix: "opts: ", old: "{ a: number }", new: "{ a: string }"))
        let m = try member("* m: Map<string, number> \u{2192} Map<string, string>")
        XCTAssertEqual(m.typeChange, ArchOutline.TypeChange(prefix: "m: ", old: "Map<string, number>", new: "Map<string, string>"))
    }

    func testAnArrowInsideBracketsIsNotTheChange() throws {
        let e = try member("* r: Record<string, (a: A) -> B> \u{2192} Other")
        XCTAssertEqual(e.typeChange?.old, "Record<string, (a: A) -> B>")
        XCTAssertEqual(e.typeChange?.new, "Other")
    }

    func testAFunctionTypedMemberIsNotATypeChange() throws {
        for line in ["* cb: (x: X) -> void", "+ cb: (x: X) \u{2192} void", "* handler: (req: Req) => void \u{2192} Handler"] {
            let e = try member(line)
            XCTAssertNil(e.typeChange, line)
            XCTAssertEqual(e.text, String(line.dropFirst(2)), "\(line): shown as written")
        }
    }

    // MARK: - A6: the signature fold is linear

    func testALongArgumentListFoldsInLinearTime() throws {
        let args = (0..<200_000).map { "a\($0)" }.joined(separator: ", ")
        let body = "a.mts\n  * func f(\(args))\n    params:\n      + z: number"
        // This thread's CPU time: by the clock, a machine that is busy with other builds fails a fold that is
        // linear, and that stops the whole unit gate.
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let o = parse(body)
        XCTAssertLessThan(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9, 1.0)
        let sig = try XCTUnwrap(o.roots.first?.children.first?.signature)
        XCTAssertEqual(sig.segments.count, 3)
        XCTAssertEqual(sig.segments.last, .text(")"))
        XCTAssertEqual(sig.segments[1], .param("z", .added))
    }

    func testAdjacentTextSegmentsStillMerge() throws {
        let o = parse("a.mts\n  * func f(a, b, c)\n    params:\n      * b: B \u{2192} C")
        XCTAssertEqual(o.roots.first?.children.first?.signature?.segments,
                       [.text("f(a, "), .param("b", .modified), .text(", c)")])
    }

    // MARK: - A12: the query is trimmed

    func testAWhitespaceQueryIsNoFilter() {
        let o = parse("a.mts\n  + func f() \u{2014} the Page thing\n  + func g()")
        XCTAssertFalse(ArchOutline.Filter(query: " ").isActive)
        XCTAssertFalse(ArchOutline.Filter(query: " \t\n").isActive)
        XCTAssertEqual(o.visibility(.init(query: " ")).shown, o.visibility(.init()).shown)
        XCTAssertEqual(o.visibility(.init(query: " ")).tally, o.counts)
    }

    func testTheQueryIsTrimmedForMatchingAndHighlighting() {
        let o = parse("a.mts\n  + func paginate() \u{2014} x\n  + func other()")
        XCTAssertEqual(o.visibility(.init(query: "  paginate ")).shown, o.visibility(.init(query: "paginate")).shown)
        XCTAssertEqual(ArchOutline.ranges(of: " pagin ", in: "Paginate").count, 1)
        XCTAssertTrue(ArchOutline.ranges(of: "   ", in: "a b").isEmpty)
        XCTAssertEqual(ArchOutline.Filter(query: " x ").isActive, true)
    }
}
