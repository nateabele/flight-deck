import XCTest
import IntakeKit

/// IntakeKit's copy of the architecture entry-key rule. FleetKit's `ArchOutlineTests` pins the
/// same literal keys for the same inputs, and `ArchOutlineCrossCheckTests` compares both live.
final class PlanArchKeysTests: XCTestCase {
    private func sample() throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "mockup-sample", withExtension: "fd-arch.txt", subdirectory: "Fixtures/Arch"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func block(_ body: String) -> String { "# Plan\n\n```fd-arch\n\(body)\n```\n" }

    func testTheMockupSamplesKeys() throws {
        let paginator = "src/resources/module/paginator.mts", defaults = "src/resources/module/defaults.mts"
        let cache = "src/resources/module/cache.mts", legacy = "src/resources/module/legacy-paginate.mts"
        XCTAssertEqual(PlanArchKeys.keys(in: block(try sample())), [
            "packages/server", "packages/sdk",
            paginator, "\(paginator)#PAGINATION_TYPES", "\(paginator)#PaginationType", "\(paginator)#PaginationMetadata",
            "\(paginator)#parse", "\(paginator)#execute",
            defaults, "\(defaults)#MergedDefaults",
            cache, "\(cache)#resolveActionConfig", "\(cache)#executeAction", "\(cache)#ResourceCache",
            "\(cache)#ResourceCache.invalidate", "\(cache)#ResourceCache.flushAll", "\(cache)#ResourceCache.read",
            legacy, "\(legacy)#paginate",
            "src/net/retry.mts",
            "src/client.mts", "src/client.mts#Client.list",
        ])
    }

    func testTheKeyRules() {
        XCTAssertEqual(PlanArchKeys.keys(in: block("a/b.mts\n  + func executeAction(x, y)\n  + class ResourceCache\n  + const MAX: number = 3")),
                       ["a/b.mts", "a/b.mts#executeAction", "a/b.mts#ResourceCache", "a/b.mts#MAX"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n  * class C\n    * method m(x)\n    + field f: number\n    > method old → new\n  * method Client.list(x)")),
                       ["a.mts", "a.mts#C", "a.mts#C.m", "a.mts#C.f", "a.mts#C.new", "a.mts#Client.list"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n  * class Client\n    * method Client.list(x)")), ["a.mts", "a.mts#Client", "a.mts#Client.list"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n  * class Outer\n    + class Inner\n      + method go()")),
                       ["a.mts", "a.mts#Outer", "a.mts#Outer.Inner", "a.mts#Outer.Inner.go"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n  > func oldName(x) → newName(x)\n  > class A -> B")), ["a.mts", "a.mts#newName", "a.mts#B"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("> packages/a → packages/b")), ["packages/b"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("packages/x\n  + func f()")), ["packages/x"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("+ func f()")), [])
        XCTAssertEqual(PlanArchKeys.keys(in: block("packages/x\n  a.mts\n    + func f()\n  b.mts\n    + func f()")),
                       ["packages/x", "a.mts", "a.mts#f", "b.mts", "b.mts#f"])
    }

    func testCommentsMarksTabsAndBlankLines() {
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n\n\t+ func f() — says -- more\n\t\t+ X.y()\n    * func g() -- note")),
                       ["a.mts", "a.mts#f", "a.mts#g"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n  ? func f()\n  +h\n  + func real()")), ["a.mts", "a.mts#real"])
    }

    func testGroupLinesAndCallsHaveNoKeysButKeywordLinesUnderThemDo() {
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n  * func f(a)\n    params:\n      + a: number\n    returns: A → B\n    calls:\n      + X.y()")),
                       ["a.mts", "a.mts#f"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("a.mts\n  * func f()\n    returns: A → B\n      + func inner()")), ["a.mts", "a.mts#f", "a.mts#inner"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("params:\ncalls:\nreturns: X")), ["params:", "calls:", "returns: X"])
    }

    func testEveryBlockCountsAndOtherFencesDoNot() {
        let plan = """
        ```fd-arch
        a.mts
        ```

        ```swift
        b.mts
        ```

        ````markdown
        ```fd-arch
        c.mts
        ```
        ````

        ```fd-arch extra
        d.mts
        ```

        ```fd-archx
        e.mts
        ```
        """
        XCTAssertEqual(PlanArchKeys.keys(in: plan), ["a.mts", "d.mts"])
    }

    func testAnUnclosedFenceRunsToTheEndLikeTheEditorDrawsIt() {
        XCTAssertEqual(PlanArchKeys.keys(in: "text\n```fd-arch\na.mts\n  + func f()"), ["a.mts", "a.mts#f"])
        XCTAssertEqual(PlanArchKeys.keys(in: "```fd-arch"), [])
    }

    func testCRLFPlansAreRead() {
        XCTAssertEqual(PlanArchKeys.keys(in: "x\r\n```fd-arch\r\na.mts\r\n  + func f()\r\n```\r\n"), ["a.mts", "a.mts#f"])
    }

    func testNoBlockNoKeys() {
        XCTAssertEqual(PlanArchKeys.keys(in: ""), [])
        XCTAssertEqual(PlanArchKeys.keys(in: "just prose"), [])
    }
}
