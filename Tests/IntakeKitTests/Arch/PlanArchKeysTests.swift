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
        let paginator = "packages/server/src/resources/module/paginator.mts", defaults = "packages/server/src/resources/module/defaults.mts"
        let cache = "packages/server/src/resources/module/cache.mts", legacy = "packages/server/src/resources/module/legacy-paginate.mts"
        XCTAssertEqual(PlanArchKeys.keys(in: block(try sample())), [
            "packages/server", "packages/sdk",
            paginator, "\(paginator)#PAGINATION_TYPES", "\(paginator)#PaginationType", "\(paginator)#PaginationMetadata",
            "\(paginator)#parse", "\(paginator)#execute",
            defaults, "\(defaults)#MergedDefaults",
            cache, "\(cache)#resolveActionConfig", "\(cache)#executeAction", "\(cache)#ResourceCache",
            "\(cache)#ResourceCache.invalidate", "\(cache)#ResourceCache.flushAll", "\(cache)#ResourceCache.read",
            legacy, "\(legacy)#paginate",
            "packages/server/src/net/retry.mts",
            "packages/sdk/src/client.mts", "packages/sdk/src/client.mts#Client.list",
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
                       ["packages/x", "packages/x/a.mts", "packages/x/a.mts#f", "packages/x/b.mts", "packages/x/b.mts#f"])
    }

    /// A3: a module under a package is keyed from the repo root.
    func testAModuleUnderAPackageIsKeyedFromTheRepoRoot() {
        XCTAssertEqual(PlanArchKeys.keys(in: block("packages/a\n  src/index.ts\n    + func f()\npackages/b\n  src/index.ts\n    + func f()")),
                       ["packages/a", "packages/a/src/index.ts", "packages/a/src/index.ts#f",
                        "packages/b", "packages/b/src/index.ts", "packages/b/src/index.ts#f"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("packages/a/\n  /src/x.ts")), ["packages/a/", "packages/a/src/x.ts"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("> packages/a → packages/b\n  src/x.ts")), ["packages/b", "packages/b/src/x.ts"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("src/x.ts\n  + func f()")), ["src/x.ts", "src/x.ts#f"])
        XCTAssertEqual(PlanArchKeys.keys(in: block("pkg\n  a.mts\n    b.mts")), ["pkg", "pkg/a.mts"])
    }

    /// A4: a `returns:` line indented under another `returns:` resolves to the same parent as the viewer's.
    func testNestedReturnsLinesResolveToTheFunctionsParent() {
        XCTAssertEqual(PlanArchKeys.keys(in: block("pkg\n  returns: A\n    returns: B\n      x.mts\n        + func h()")),
                       ["pkg", "pkg/x.mts", "pkg/x.mts#h"])
    }

    /// A1: past the depth cap a line stays a leaf, as in the viewer's tree.
    func testADeepBlockIsReadWithTheSameCapAsTheViewer() {
        var body = "a.mts\n"
        for i in 1...200 { body += String(repeating: " ", count: i) + "+ func f\(i)()\n" }
        XCTAssertEqual(PlanArchKeys.keys(in: block(body)).count, 201)
        var nested = "a.mts\n"
        for i in 1...100 { nested += String(repeating: " ", count: 2 * i) + "+ class C\(i)\n" }
        // C1...C62 nest (a.mts is depth 1); C63 on are leaves under C62, so they are not qualified by each other.
        let keys = PlanArchKeys.keys(in: block(nested))
        let chain = (1...62).map { "C\($0)" }.joined(separator: ".")
        XCTAssertTrue(keys.contains("a.mts#\(chain)"))
        XCTAssertTrue(keys.contains("a.mts#\(chain).C63"))
        XCTAssertTrue(keys.contains("a.mts#\(chain).C64"), "C64 is a sibling of C63, not nested in it")
        XCTAssertFalse(keys.contains("a.mts#\(chain).C63.C64"))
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
