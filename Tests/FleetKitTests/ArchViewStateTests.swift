import XCTest
import FleetKit

/// The viewer's rules without a view (plan architecture view, spec §3, §4): what opens, what a
/// filter keeps, the flat rows, the footer, and how fast a 300-entry block filters.
final class ArchViewStateTests: XCTestCase {
    static let block = """
    * packages/server
      + src/resources/module/paginator.mts
        + interface PaginationMetadata
          + total?: number
          + cursor?: string
        + func parse(raw: Record<string, unknown>) → PaginationConfig | null
          + z.object().safeParse()
      * src/resources/module/cache.mts
        * func executeAction(resourceAction, params, options?)
          params:
            + options?: ExecuteOptions
            - legacy: boolean
          returns: Promise<unknown> → Promise<PageResult>
          calls:
            + Paginator.parse()
            - Legacy.paginate()
      - src/resources/module/legacy-paginate.mts
        - func paginate(action, params, max)
    * packages/sdk
      * src/client.mts
        * method Client.list(resource, params)
    """

    private func state(opensAll: Bool = false, scope: Set<String>? = nil) -> ArchViewState {
        ArchViewState(outline: ArchOutline.parse(Self.block), opensAll: opensAll, scope: scope)
    }

    private func names(_ rows: [ArchViewState.Row]) -> [String] {
        rows.map { row in
            switch row.content {
            case .entry(let e, _, _): String(repeating: " ", count: row.depth) + e.text
            case .heading(let h): String(repeating: " ", count: row.depth) + h
            }
        }
    }

    func testInlineThePackagesAndModulesOpenAndTheSymbolsStayClosed() {
        let s = state()
        XCTAssertEqual(names(s.rows), [
            "packages/server",
            " src/resources/module/paginator.mts",
            "  PaginationMetadata",
            "  parse(raw: Record<string, unknown>) → PaginationConfig | null",
            " src/resources/module/cache.mts",
            "  executeAction(resourceAction, params, options?)",
            " src/resources/module/legacy-paginate.mts",
            "  paginate(action, params, max)",
            "packages/sdk",
            " src/client.mts",
            "  Client.list(resource, params)",
        ])
    }

    func testEveryRowOpensInTheInspector() {
        let rows = state(opensAll: true).rows
        let text = names(rows)
        XCTAssertTrue(text.contains("   total?: number"), "\(text)")
        XCTAssertTrue(text.contains("   PARAMETERS"), "\(text)")
        XCTAssertTrue(text.contains("   CALLS OUT OF MODULE"), "\(text)")
    }

    func testAnOpenFunctionListsParametersThenCallsUnderTheirHeadings() {
        var s = state()
        guard case .entry(let execute, _, _)? = s.rows.first(where: {
            if case .entry(let e, _, _) = $0.content { return e.text.hasPrefix("executeAction") } else { return false }
        })?.content else { return XCTFail("no executeAction row") }
        s.toggle(execute)
        let text = names(s.rows)
        let start = try! XCTUnwrap(text.firstIndex(of: "  executeAction(resourceAction, params, options?)"))
        XCTAssertEqual(Array(text[start...].prefix(7)), [
            "  executeAction(resourceAction, params, options?)",
            "   PARAMETERS", "   options?: ExecuteOptions", "   legacy: boolean",
            "   CALLS OUT OF MODULE", "   Paginator.parse()", "   Legacy.paginate()",
        ])
    }

    func testAClosedRowKnowsItsChangeCountsAndAnOpenOneIsMarkedOpen() {
        let s = state()
        guard case .entry(let server, let open, let expandable)? = s.rows.first?.content else { return XCTFail() }
        XCTAssertTrue(open); XCTAssertTrue(expandable)
        XCTAssertFalse(server.counts.isEmpty)
        let closed = s.rows.compactMap { row -> (ArchOutline.Entry, Bool)? in
            if case .entry(let e, let open, _) = row.content, e.text.hasPrefix("executeAction") { return (e, open) } else { return nil }
        }
        XCTAssertEqual(closed.first?.1, false)
        XCTAssertEqual(closed.first?.0.counts, ArchOutline.Counts(added: 2, removed: 2, modified: 0, moved: 0))
    }

    func testFilteringKeepsMatchesAndTheirAncestorsAndOpensThem() {
        var s = state()
        s.query = "legacy"
        let text = names(s.rows)
        XCTAssertEqual(text, [
            "packages/server", " src/resources/module/cache.mts", "  executeAction(resourceAction, params, options?)",
            "   PARAMETERS", "   legacy: boolean", "   CALLS OUT OF MODULE", "   Legacy.paginate()",
            " src/resources/module/legacy-paginate.mts",
        ])
        XCTAssertEqual(s.visibility.tally, ArchOutline.Counts(removed: 3), "the tally counts the matches: the module and two lines")
    }

    func testAChipNarrowsToThatKindOfChange() {
        var s = state()
        s.marks = [.removed]
        XCTAssertEqual(s.visibility.tally, ArchOutline.Counts(removed: 4))
        XCTAssertFalse(names(s.rows).contains("packages/sdk"))
        s.marks = [.removed, .moved]
        XCTAssertEqual(s.visibility.tally.moved, 0)
    }

    func testNothingMatchingLeavesNoRowsAndClearRestoresThem() {
        var s = state()
        s.query = "websocket"
        XCTAssertTrue(s.visibility.isEmpty)
        XCTAssertTrue(s.rows.isEmpty)
        s.marks = [.added]
        s.clear()
        XCTAssertEqual(s.query, ""); XCTAssertTrue(s.marks.isEmpty)
        XCTAssertFalse(s.rows.isEmpty)
    }

    func testAScopeShowsTheCitedEntriesAndTheirAncestorsAndAnEmptyScopeShowsNothing() {
        var s = state(opensAll: true, scope: ["packages/server/src/resources/module/cache.mts#executeAction"])
        let text = names(s.rows)
        XCTAssertEqual(text.first, "packages/server")
        XCTAssertTrue(text.contains("  executeAction(resourceAction, params, options?)"))
        XCTAssertFalse(text.contains("packages/sdk"))
        XCTAssertFalse(text.contains(" src/resources/module/paginator.mts"))
        s.scope = []
        XCTAssertTrue(s.rows.isEmpty, "a task that cites nothing")
        s.scope = nil
        XCTAssertFalse(s.rows.isEmpty, "Whole plan")
    }

    func testExpandAllCollapseAllAndABranchToggle() {
        var s = state()
        s.expandAll()
        XCTAssertTrue(names(s.rows).contains("   total?: number"))
        s.collapseAll()
        XCTAssertEqual(names(s.rows), ["packages/server", "packages/sdk"])
        guard case .entry(let server, _, _)? = s.rows.first?.content else { return XCTFail() }
        s.toggle(server, branch: true)
        XCTAssertTrue(names(s.rows).contains("   total?: number"), "⌥-click opens the whole branch")
        s.toggle(server, branch: true)
        XCTAssertEqual(names(s.rows), ["packages/server", "packages/sdk"])
    }

    func testTheFooterCountsPackagesAndModules() {
        XCTAssertEqual(state().footer, "2 packages \u{00B7} 4 modules")
    }

    func testAnEditedBlockKeepsTheFilterAndResetsWhatWasOpened() {
        var s = state()
        s.query = "client"
        s.update(outline: ArchOutline.parse("* packages/sdk\n  * src/client.mts\n    * method Client.get()"))
        XCTAssertEqual(s.query, "client")
        XCTAssertEqual(names(s.rows).last, "  Client.get()")
    }

    /// A space typed in the filter field is no filter (`Filter.trimmedQuery`): the block keeps its default opening.
    func testAWhitespaceOnlyQueryIsNoFilter() {
        var s = state()
        let before = names(s.rows)
        s.query = "  "
        XCTAssertFalse(s.isFiltering)
        XCTAssertEqual(names(s.rows), before, "the tree does not collapse")
    }

    func testTheEmptyStateSaysWhyNothingShows() {
        var s = state()
        XCTAssertNil(s.emptyReason)
        s.query = "websocket"
        XCTAssertEqual(s.emptyReason, .noMatch(query: "websocket"))
        s.query = ""; s.marks = [.moved]; s.scope = ["nowhere#x"]
        XCTAssertEqual(s.emptyReason, .noMatchingChange)
        s.marks = []
        XCTAssertEqual(s.emptyReason, .scopedOut, "a stale citation: nothing to clear")
        let blank = ArchViewState(outline: ArchOutline.parse("\n\n"))
        XCTAssertEqual(blank.emptyReason, .noEntries, "a block that lists nothing is not a task's scope")
    }

    /// 300 entries, a keystroke at a time: the outline is parsed once and only the filter reruns.
    func testFilteringThreeHundredEntriesIsFast() {
        var text = "* packages/big\n"
        for m in 0..<20 {
            text += "  * src/module\(m).mts\n"
            for f in 0..<14 { text += "    + func handler\(m)_\(f)(a, b) → Result — does thing \(f)\n" }
        }
        let outline = ArchOutline.parse(text)
        XCTAssertGreaterThanOrEqual(outline.counts.total, 300)
        var s = ArchViewState(outline: outline)
        let start = Date()
        var rowCount = 0
        for q in ["h", "ha", "han", "hand", "handler1", "handler12", "handler12_3"] {
            s.query = q
            rowCount = s.rows.count
        }
        let each = Date().timeIntervalSince(start) / 7
        print("ARCH-PERF filter+rows over \(outline.counts.total) entries: \(String(format: "%.2f", each * 1000)) ms per keystroke (\(rowCount) rows last)")
        XCTAssertLessThan(each, 0.05)
    }
}
