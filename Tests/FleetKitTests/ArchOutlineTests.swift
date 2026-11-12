import XCTest
@testable import FleetKit

/// The plan architecture view's parser (spec §2), its counts, filter and highlight ranges (§3, §4).
final class ArchOutlineTests: XCTestCase {
    typealias Entry = ArchOutline.Entry

    /// The approved mockup's whole sample block (`<script id="markup">`), verbatim.
    static let sample = """
    * packages/server
      + src/resources/module/paginator.mts
        + const PAGINATION_TYPES: readonly ["offset", "cursor", "page"]
        + type PaginationType = (typeof PAGINATION_TYPES)[number]
        + interface PaginationMetadata
          + total?: number
          + cursor?: string
          + nextPage?: number
        + func parse(raw: Record<string, unknown>) → PaginationConfig | null
          + z.object().safeParse()
        + func execute({ config, params, run, page?, paginate? }) → Promise<unknown>
          + run() — the caller's fetch of one page; tracking runs inside it
      * src/resources/module/defaults.mts
        * interface MergedDefaults
          + pagination?: PaginationConfig
          * timeout: number → Duration
      * src/resources/module/cache.mts
        * func resolveActionConfig(action, scopes)
          calls:
            * Defaults.merge(["http"] → ["http", "pagination"])
        * func executeAction(resourceAction, params, options?)
          params:
            + options?: ExecuteOptions
            * params: Params → Params & PageParams — @page and @paginate are taken out before the Zod parse
            - legacy: boolean
          returns: Promise<unknown> → Promise<PageResult>
          calls:
            resourceAction.paramsType.parse()
            + Paginator.parse()
            + Paginator.execute() — wraps trackAPICall, handler and extractResponseJSON
            - Legacy.paginate()
        * class ResourceCache
          + pageSize: number
          * method invalidate(key)
            params:
              + scope?: CacheScope
          - method flushAll() — callers use invalidate(key, "all")
          > method get → read
      - src/resources/module/legacy-paginate.mts
        - func paginate(action, params, max)
      > src/http/retry.mts → src/net/retry.mts
    * packages/sdk
      * src/client.mts
        * method Client.list(resource, params)
          params:
            + page?: number
          calls:
            + Pagination.envelope()
    """

    /// A module's key under a package is `<package>/<module path>` (the sample's modules are all under `packages/server`).
    private let paginator = "packages/server/src/resources/module/paginator.mts"
    private let defaults = "packages/server/src/resources/module/defaults.mts"
    private let cache = "packages/server/src/resources/module/cache.mts"
    private let legacy = "packages/server/src/resources/module/legacy-paginate.mts"
    /// The module path as the line writes it.
    private func written(_ key: String) -> String { String(key.dropFirst("packages/server/".count)) }

    private func parse(_ s: String) -> ArchOutline { ArchOutline.parse(s) }

    /// The first entry (depth first) whose key is `key`.
    private func entry(_ o: ArchOutline, _ key: String, file: StaticString = #filePath, line: UInt = #line) throws -> Entry {
        func find(_ es: [Entry]) -> Entry? {
            for e in es { if e.key == key { return e }; if let h = find(e.contents) { return h } }
            return nil
        }
        return try XCTUnwrap(find(o.roots), "no entry keyed \(key)", file: file, line: line)
    }

    /// The only entry of a one-line block.
    private func only(_ line: String, file: StaticString = #filePath, line l: UInt = #line) throws -> Entry {
        let o = parse(line)
        XCTAssertEqual(o.roots.count, 1, file: file, line: l)
        return try XCTUnwrap(o.roots.first, file: file, line: l)
    }

    // MARK: - The grammar table (spec §2)

    func testEveryMarkReadsAsItsMeaning() throws {
        XCTAssertEqual(try only("+ a/b.mts").mark, .added)
        XCTAssertEqual(try only("- a/b.mts").mark, .removed)
        XCTAssertEqual(try only("* a/b.mts").mark, .modified)
        XCTAssertEqual(try only("> a/b.mts → a/c.mts").mark, .moved)
        XCTAssertEqual(try only("a/b.mts").mark, .context)
    }

    func testAMoveHasOldAndNewSides() throws {
        let e = try only("> src/http/retry.mts → src/net/retry.mts")
        XCTAssertEqual(e.move, ArchOutline.Change(old: "src/http/retry.mts", new: "src/net/retry.mts"))
        XCTAssertEqual(e.text, "src/http/retry.mts → src/net/retry.mts")
        XCTAssertEqual(e.kind, .module)
    }

    func testAMoveAlsoAcceptsAnAsciiArrowAndNormalisesIt() throws {
        let e = try only("> src/http/retry.mts -> src/net/retry.mts")
        XCTAssertEqual(e.move, ArchOutline.Change(old: "src/http/retry.mts", new: "src/net/retry.mts"))
        XCTAssertEqual(e.text, "src/http/retry.mts → src/net/retry.mts")
        XCTAssertEqual(e.key, "src/net/retry.mts")
    }

    func testAMoveWithNoArrowHasNoSides() throws {
        let e = try only("> src/a.mts")
        XCTAssertNil(e.move)
        XCTAssertEqual(e.text, "src/a.mts")
        XCTAssertEqual(e.key, "src/a.mts")
    }

    func testACommentFollowsAnEmDashOrTwoHyphens() throws {
        let dash = try only("+ func f() — says what the line cannot")
        XCTAssertEqual(dash.text, "f()")
        XCTAssertEqual(dash.comment, "says what the line cannot")
        let hyphens = try only("+ func f() -- says what the line cannot")
        XCTAssertEqual(hyphens.text, "f()")
        XCTAssertEqual(hyphens.comment, "says what the line cannot")
        XCTAssertNil(try only("+ func f()").comment)
    }

    func testTheFirstCommentSeparatorWins() throws {
        let e = try only("+ func f() -- first — second")
        XCTAssertEqual(e.text, "f()")
        XCTAssertEqual(e.comment, "first — second")
        let g = try only("+ func f() — first -- second")
        XCTAssertEqual(g.comment, "first -- second")
    }

    func testAHyphenInsideATextIsNotAComment() throws {
        let e = try only("+ const a-b = 1")
        XCTAssertEqual(e.text, "a-b = 1")
        XCTAssertNil(e.comment)
    }

    func testEveryKindKeywordSetsTheKindAndIsDroppedFromTheText() throws {
        let words: [(String, ArchOutline.Kind)] = [
            ("class", .class), ("struct", .struct), ("enum", .enum), ("interface", .interface), ("protocol", .protocol),
            ("type", .type), ("func", .function), ("method", .method), ("init", .initializer), ("const", .const),
            ("let", .let), ("var", .var), ("field", .field), ("case", .case), ("extension", .extension),
            ("trait", .trait), ("impl", .impl),
        ]
        for (word, kind) in words {
            let o = parse("a.mts\n  + \(word) Thing")
            let e = try XCTUnwrap(o.roots.first?.children.first, word)
            XCTAssertEqual(e.kind, kind, word)
            XCTAssertEqual(e.text, "Thing", word)
            XCTAssertEqual(e.kind.label, word, word)
            XCTAssertEqual(e.key, "a.mts#Thing", word)
        }
    }

    func testFunctionIsTheSameAsFunc() throws {
        let o = parse("a.mts\n  + function go(x)")
        let e = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(e.kind, .function)
        XCTAssertEqual(e.kind.label, "func")
        XCTAssertEqual(e.text, "go(x)")
        XCTAssertEqual(e.key, "a.mts#go")
    }

    func testATopLevelLineWithNoKeywordIsAPackageAndUnderAPackageAModule() throws {
        let o = parse("packages/server\n  src/a.mts\n    + func f()")
        let pkg = try XCTUnwrap(o.roots.first)
        XCTAssertEqual(pkg.kind, .package)
        XCTAssertEqual(pkg.kind.label, "pkg")
        XCTAssertEqual(pkg.children.first?.kind, .module)
        XCTAssertEqual(pkg.children.first?.kind.label, "module")
    }

    func testATopLevelPathWithAFileExtensionIsAModule() throws {
        XCTAssertEqual(try only("src/client.mts").kind, .module)
        XCTAssertEqual(try only("packages/server").kind, .package)
        XCTAssertEqual(try only("Package.swift").kind, .module)
        XCTAssertEqual(try only(".github").kind, .package)
        XCTAssertEqual(try only("v1.").kind, .package)
    }

    func testAMemberUnderATypeIsAMemberWithATypeChange() throws {
        let o = parse("a.mts\n  * interface Cfg\n    + total?: number\n    * timeout: number → Duration")
        let cfg = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(cfg.children.map(\.kind), [.member, .member])
        XCTAssertNil(cfg.children[0].typeChange)
        XCTAssertEqual(cfg.children[1].typeChange, ArchOutline.TypeChange(prefix: "timeout: ", old: "number", new: "Duration"))
        XCTAssertEqual(cfg.children[1].kind.label, "")
    }

    func testAnAsciiArrowIsATypeChangeOnlyOnAModifiedLine() throws {
        let o = parse("a.mts\n  * interface Cfg\n    * cb: (x) -> void\n    + cb2: (x) -> void\n    * n: A -> B")
        let kids = try XCTUnwrap(o.roots.first?.children.first?.children)
        XCTAssertNil(kids[0].typeChange, "a function type is a type, not a change")
        XCTAssertEqual(kids[0].text, "cb: (x) -> void")
        XCTAssertNil(kids[1].typeChange)
        XCTAssertEqual(kids[1].text, "cb2: (x) -> void")
        XCTAssertEqual(kids[2].typeChange, ArchOutline.TypeChange(prefix: "n: ", old: "A", new: "B"))
        XCTAssertEqual(kids[2].text, "n: A → B")
    }

    func testAnArrowWithNoColonIsNotATypeChange() throws {
        let o = parse("a.mts\n  * interface Cfg\n    * thing → other")
        XCTAssertNil(o.roots.first?.children.first?.children.first?.typeChange)
    }

    func testAMovedMemberIsAMoveNotATypeChange() throws {
        let o = parse("a.mts\n  * class C\n    > method get → read\n    > a: X → Y")
        let kids = try XCTUnwrap(o.roots.first?.children.first?.children)
        XCTAssertEqual(kids[0].move, ArchOutline.Change(old: "get", new: "read"))
        XCTAssertEqual(kids[0].kind, .method)
        XCTAssertEqual(kids[1].move, ArchOutline.Change(old: "a: X", new: "Y"))
        XCTAssertNil(kids[1].typeChange)
    }

    func testParamsOpensParameterChanges() throws {
        let o = parse("""
        a.mts
          * func f(a, b)
            params:
              + c?: number
              - b: string
              * a: A → B
        """)
        let f = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(f.paramChanges.map(\.mark), [.added, .removed, .modified])
        XCTAssertEqual(f.paramChanges.map(\.kind), [.param, .param, .param])
        XCTAssertEqual(f.paramChanges[2].typeChange?.new, "B")
        XCTAssertTrue(f.children.isEmpty)
        XCTAssertTrue(f.calls.isEmpty)
    }

    func testReturnsIsAChangedReturnTypeAndNotAnEntry() throws {
        let o = parse("a.mts\n  * func f()\n    returns: Promise<A> → Promise<B> — now paged")
        let f = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(f.returnChange, ArchOutline.ReturnChange(old: "Promise<A>", new: "Promise<B>", comment: "now paged"))
        XCTAssertTrue(f.contents.isEmpty)
    }

    func testReturnsAcceptsAnAsciiArrowAndAPlainReturnType() throws {
        let a = parse("a.mts\n  * func f()\n    returns: A -> B")
        XCTAssertEqual(a.roots.first?.children.first?.returnChange, ArchOutline.ReturnChange(old: "A", new: "B", comment: nil))
        let b = parse("a.mts\n  * func f()\n    returns: B")
        XCTAssertEqual(b.roots.first?.children.first?.returnChange, ArchOutline.ReturnChange(old: "", new: "B", comment: nil))
    }

    func testCallsOpensCallsThatLeaveTheModule() throws {
        let o = parse("a.mts\n  * func f()\n    calls:\n      + X.y()\n      Z.w()")
        let f = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(f.calls.map(\.text), ["X.y()", "Z.w()"])
        XCTAssertEqual(f.calls.map(\.kind), [.call, .call])
        XCTAssertEqual(f.calls.map(\.mark), [.added, .context])
        XCTAssertNil(f.calls[0].key)
    }

    func testCallLinesMaySitDirectlyUnderAFunctionWithoutCalls() throws {
        let o = parse("a.mts\n  + func f()\n    + X.y()\n    + method m()\n      + Q.r()")
        let f = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(f.calls.map(\.text), ["X.y()"])
        XCTAssertEqual(f.children.map(\.kind), [.method], "a keyword line under a function is a symbol, not a call")
        XCTAssertEqual(f.children.first?.calls.map(\.text), ["Q.r()"])
    }

    func testAnythingElseUnderAFunctionOrMethodIsACall() throws {
        let o = parse("a.mts\n  * func f()\n    something odd\n  * method m()\n    just text")
        let kids = try XCTUnwrap(o.roots.first?.children)
        XCTAssertEqual(kids[0].calls.map(\.text), ["something odd"])
        XCTAssertEqual(kids[1].calls.map(\.text), ["just text"])
    }

    func testGroupLinesAndDirectCallsMergeInSourceOrder() throws {
        let o = parse("a.mts\n  * func f()\n    A.a()\n    calls:\n      B.b()\n    C.c()")
        XCTAssertEqual(o.roots.first?.children.first?.calls.map(\.text), ["A.a()", "B.b()", "C.c()"])
    }

    // MARK: - The mockup's sample

    /// IntakeKit's tests and the cross-check read the sample from a fixture; it must be this one.
    func testTheSharedFixtureIsTheMockupsSample() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "mockup-sample", withExtension: "fd-arch.txt", subdirectory: "Fixtures/Arch"))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(text.trimmingCharacters(in: .newlines), Self.sample)
    }

    func testTheSampleParsesToTheMockupsTree() throws {
        let o = parse(Self.sample)
        XCTAssertEqual(o.roots.map(\.text), ["packages/server", "packages/sdk"])
        let server = o.roots[0]
        XCTAssertEqual(server.children.map(\.text), [paginator, defaults, cache, legacy].map(written) + [
                                                     "src/http/retry.mts → src/net/retry.mts"])
        XCTAssertEqual(server.children.map(\.mark), [.added, .modified, .modified, .removed, .moved])
        let pag = server.children[0]
        XCTAssertEqual(pag.children.map(\.kind), [.const, .type, .interface, .function, .function])
        XCTAssertEqual(pag.children[2].children.map(\.text), ["total?: number", "cursor?: string", "nextPage?: number"])
        XCTAssertEqual(pag.children[3].calls.map(\.text), ["z.object().safeParse()"])
        XCTAssertEqual(pag.children[4].calls.first?.comment, "the caller's fetch of one page; tracking runs inside it")
        let exec = try entry(o, "\(cache)#executeAction")
        XCTAssertEqual(exec.paramChanges.map(\.mark), [.added, .modified, .removed])
        XCTAssertEqual(exec.paramChanges[1].comment, "@page and @paginate are taken out before the Zod parse")
        XCTAssertEqual(exec.paramChanges[1].typeChange, ArchOutline.TypeChange(prefix: "params: ", old: "Params", new: "Params & PageParams"))
        XCTAssertEqual(exec.returnChange?.new, "Promise<PageResult>")
        XCTAssertEqual(exec.calls.map(\.mark), [.context, .added, .added, .removed])
        XCTAssertEqual(exec.calls[2].comment, "wraps trackAPICall, handler and extractResponseJSON")
        let rc = try entry(o, "\(cache)#ResourceCache")
        XCTAssertEqual(rc.children.map(\.kind), [.member, .method, .method, .method])
        XCTAssertEqual(rc.children[2].comment, "callers use invalidate(key, \"all\")")
        XCTAssertEqual(rc.children[3].move, ArchOutline.Change(old: "get", new: "read"))
        let merge = try XCTUnwrap(try entry(o, "\(cache)#resolveActionConfig").calls.first)
        XCTAssertEqual(merge.text, "Defaults.merge([\"http\"] → [\"http\", \"pagination\"])")
        XCTAssertNil(merge.typeChange)
    }

    func testTheSamplesSignatureFoldsInItsParameterAndReturnChanges() throws {
        let exec = try entry(parse(Self.sample), "\(cache)#executeAction")
        let sig = try XCTUnwrap(exec.signature)
        XCTAssertEqual(sig.segments, [
            .text("executeAction("),
            .text("resourceAction, "),
            .param("params", .modified),
            .text(", "),
            .param("options?", .added),
            .text(", "),
            .param("legacy", .removed),
            .text(")"),
        ].mergedText())
        XCTAssertEqual(sig.returnChange?.old, "Promise<unknown>")
        XCTAssertEqual(sig.returnChange?.new, "Promise<PageResult>")
    }

    func testASignatureKeepsTheWrittenTailWhenThereIsNoReturnChange() throws {
        let o = parse("a.mts\n  * func f(a, b) → Promise<X>\n    params:\n      + c: number")
        let sig = try XCTUnwrap(o.roots.first?.children.first?.signature)
        XCTAssertEqual(sig.segments, [.text("f(a, b, "), .param("c", .added), .text(") → Promise<X>")])
        XCTAssertNil(sig.returnChange)
    }

    func testASignatureSplitsArgumentsOutsideBracketsAndGenerics() throws {
        let o = parse("""
        a.mts
          * func parse(raw: Record<string, unknown>, { config, run }, cb: (a, b) -> void)
            params:
              * raw: Record<string, unknown> → Raw
              + extra: number
        """)
        let sig = try XCTUnwrap(o.roots.first?.children.first?.signature)
        XCTAssertEqual(sig.segments, [
            .text("parse("), .param("raw: Record<string, unknown>", .modified),
            .text(", { config, run }, cb: (a, b) -> void, "), .param("extra", .added), .text(")"),
        ])
    }

    func testAFunctionWithNoParenthesesStillGetsASignature() throws {
        let o = parse("a.mts\n  * func f\n    params:\n      + x: number")
        let sig = try XCTUnwrap(o.roots.first?.children.first?.signature)
        XCTAssertEqual(sig.segments, [.text("f("), .param("x", .added), .text(")")])
    }

    func testOnlyAChangedFunctionHasASignature() throws {
        let o = parse(Self.sample)
        XCTAssertNil(try entry(o, "\(paginator)#parse").signature)
        XCTAssertNil(try entry(o, "\(cache)#resolveActionConfig").signature)
        XCTAssertNotNil(try entry(o, "\(cache)#ResourceCache.invalidate").signature)
    }

    // MARK: - Tolerance

    func testBlankLinesAreIgnored() throws {
        let o = parse("\n\na.mts\n\n   \n  + func f()\n\n")
        XCTAssertEqual(o.roots.first?.children.map(\.text), ["f()"])
    }

    func testTabsCountAsFourSpaces() throws {
        let o = parse("a.mts\n\t+ func f()\n\t\t+ X.y()\n    + func g()")
        let kids = try XCTUnwrap(o.roots.first?.children)
        XCTAssertEqual(kids.map(\.text), ["f()", "g()"], "a tab and four spaces are the same level")
        XCTAssertEqual(kids[0].calls.map(\.text), ["X.y()"])
    }

    func testIndentationIsRelativeNotExact() throws {
        // 1 space under 0, then 5 (child of the 1), then 3: the nearest line above with less
        // indentation is the 1, so it is that line's child, not the 5's.
        let o = parse("a.mts\n + func f()\n     + X.y()\n   + func g()")
        let f = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(o.roots.first?.children.count, 1)
        XCTAssertEqual(f.calls.map(\.text), ["X.y()"])
        XCTAssertEqual(f.children.map(\.text), ["g()"])
    }

    func testAFirstLineIndentedStillDraws() throws {
        let o = parse("    src/a.mts\n      + func f()\n  src/b.mts")
        XCTAssertEqual(o.roots.map(\.text), ["src/a.mts", "src/b.mts"])
        XCTAssertEqual(o.roots[0].children.map(\.text), ["f()"])
    }

    func testADedentBelowTheFirstLineBecomesATopLevelEntry() throws {
        let o = parse("      a.mts\n  b.mts\nc.mts")
        XCTAssertEqual(o.roots.map(\.text), ["a.mts", "b.mts", "c.mts"])
    }

    func testAnUnknownMarkIsAContextEntryWithItsWholeText() throws {
        let o = parse("a.mts\n  ? func f()\n  ~ g\n  +h\n  +  spaced\n  x")
        let kids = try XCTUnwrap(o.roots.first?.children)
        XCTAssertEqual(kids.map(\.mark), [.context, .context, .context, .added, .context])
        XCTAssertEqual(kids.map(\.text), ["? func f()", "~ g", "+h", "spaced", "x"])
        XCTAssertEqual(kids.map(\.kind), [.member, .member, .member, .member, .member])
    }

    func testALoneMarkIsContext() throws {
        let e = try only("+")
        XCTAssertEqual(e.mark, .context)
        XCTAssertEqual(e.text, "+")
    }

    func testWindowsLineEndingsAndTrailingSpacesParseTheSame() throws {
        let unix = parse("a.mts\n  + func f()   \n    + X.y()")
        let windows = parse("a.mts\r\n  + func f()   \r\n    + X.y()\r\n")
        XCTAssertEqual(unix, windows)
    }

    func testAGroupLineAtTheTopLevelIsAnOrdinaryLine() throws {
        let o = parse("params:\ncalls:\nreturns: X")
        XCTAssertEqual(o.roots.map(\.text), ["params:", "calls:", "returns: X"])
        XCTAssertEqual(o.roots.map(\.kind), [.package, .package, .package])
    }

    func testLinesUnderAReturnsLineBelongToItsFunction() throws {
        let o = parse("a.mts\n  * func f()\n    returns: A → B\n      X.y()")
        let f = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(f.returnChange?.new, "B")
        XCTAssertEqual(f.calls.map(\.text), ["X.y()"])
    }

    func testEmptyAndWhitespaceTextParseToNothing() {
        XCTAssertTrue(parse("").isEmpty)
        XCTAssertTrue(parse("\n  \n\t\n").isEmpty)
        XCTAssertEqual(parse("").counts, ArchOutline.Counts())
        XCTAssertEqual(parse("").keys, [])
    }

    func testAKeywordAloneIsAnEntryWithEmptyText() throws {
        let o = parse("a.mts\n  + func")
        let f = try XCTUnwrap(o.roots.first?.children.first)
        XCTAssertEqual(f.kind, .function)
        XCTAssertEqual(f.text, "")
        XCTAssertNil(f.key)
    }

    func testEntryIDsAreUniqueAndFollowTheSource() throws {
        let o = parse(Self.sample)
        var ids: [Int] = []
        func walk(_ es: [Entry]) { for e in es { ids.append(e.id); walk(e.contents) } }
        walk(o.roots)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(o.roots[0].id, 0)
        XCTAssertEqual(o.entry(id: o.roots[1].id)?.text, "packages/sdk")
        XCTAssertNil(o.entry(id: 9999))
    }

    // MARK: - Keys (spec §2)

    func testTheSamplesKeysAreExactlyThePackagesModulesAndSymbols() {
        XCTAssertEqual(parse(Self.sample).keys, [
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

    func testAModulesKeyIsItsFullPathAndAMovedModulesKeyIsItsNewSide() throws {
        let o = parse(Self.sample)
        XCTAssertEqual(try entry(o, cache).kind, .module)
        XCTAssertNil(o.keys.first { $0.contains("http/retry") })
        XCTAssertEqual(try entry(o, "packages/server/src/net/retry.mts").move?.old, "src/http/retry.mts")
    }

    /// A3: the same relative module path in two packages is two keys, so a task citing one never scopes to the other.
    func testTheSameModulePathInTwoPackagesHasTwoKeys() {
        let o = parse("packages/a\n  src/index.ts\n    + func f()\npackages/b\n  src/index.ts\n    + func f()")
        XCTAssertEqual(o.keys, ["packages/a", "packages/a/src/index.ts", "packages/a/src/index.ts#f",
                                "packages/b", "packages/b/src/index.ts", "packages/b/src/index.ts#f"])
    }

    func testAPackagePathWithASlashDoesNotDoubleIt() {
        XCTAssertEqual(parse("packages/a/\n  /src/x.ts").keys, ["packages/a/", "packages/a/src/x.ts"])
        XCTAssertEqual(parse("packages/a\n  src//x.ts").keys, ["packages/a", "packages/a/src//x.ts"], "only the join is normalised")
    }

    func testAMovedPackageKeysItsModulesUnderTheNewSide() {
        XCTAssertEqual(parse("> packages/a → packages/b\n  src/x.ts").keys, ["packages/b", "packages/b/src/x.ts"])
    }

    func testATopLevelModuleKeepsItsOwnPathAndOnlyADirectChildOfAPackageIsJoined() {
        XCTAssertEqual(parse("src/x.ts\n  + func f()").keys, ["src/x.ts", "src/x.ts#f"])
        XCTAssertEqual(parse("pkg\n  a.mts\n    b.mts").keys, ["pkg", "pkg/a.mts"], "a member under a module is not a module")
    }

    func testASymbolsKeyIsItsModulePathAndFirstIdentifier() throws {
        let o = parse("a/b.mts\n  + func executeAction(x, y)\n  + class ResourceCache\n  + const MAX: number = 3\n  + type T = string")
        XCTAssertEqual(o.keys, ["a/b.mts", "a/b.mts#executeAction", "a/b.mts#ResourceCache", "a/b.mts#MAX", "a/b.mts#T"])
    }

    func testAMethodInAClassIsKeyedUnderTheClass() {
        let o = parse("a.mts\n  * class C\n    * method m(x)\n    + field f: number\n    > method old → new\n  * method Client.list(x)")
        XCTAssertEqual(o.keys, ["a.mts", "a.mts#C", "a.mts#C.m", "a.mts#C.f", "a.mts#C.new", "a.mts#Client.list"])
    }

    func testAMethodNamedWithItsClassIsNotQualifiedTwice() {
        let o = parse("a.mts\n  * class Client\n    * method Client.list(x)")
        XCTAssertEqual(o.keys, ["a.mts", "a.mts#Client", "a.mts#Client.list"])
    }

    func testNestedTypesAreQualifiedByTheirOwner() {
        let o = parse("a.mts\n  * class Outer\n    + class Inner\n      + method go()")
        XCTAssertEqual(o.keys, ["a.mts", "a.mts#Outer", "a.mts#Outer.Inner", "a.mts#Outer.Inner.go"])
    }

    func testAMoveUsesTheNewSideForASymbol() {
        let o = parse("a.mts\n  > func oldName(x) → newName(x)\n  > class A → B")
        XCTAssertEqual(o.keys, ["a.mts", "a.mts#newName", "a.mts#B"])
    }

    func testAPackagesKeyIsItsPath() {
        XCTAssertEqual(parse("packages/server").keys, ["packages/server"])
        XCTAssertEqual(parse("> packages/a → packages/b").keys, ["packages/b"])
    }

    func testMembersParametersCallsAndReturnsHaveNoKey() throws {
        let o = parse(Self.sample)
        let keyed = try entry(o, "\(cache)#executeAction")
        for e in keyed.paramChanges + keyed.calls { XCTAssertNil(e.key, e.text) }
        XCTAssertNil(try entry(o, "\(defaults)#MergedDefaults").children.first?.key)
    }

    func testASymbolWithNoModuleHasNoKey() {
        XCTAssertEqual(parse("packages/x\n  + func f()").keys, ["packages/x"])
        XCTAssertEqual(parse("+ func f()").keys, [])
    }

    func testASymbolUnderANestedModuleUsesTheNearestModule() {
        let o = parse("packages/x\n  a.mts\n    + func f()\n  b.mts\n    + func f()")
        XCTAssertEqual(o.keys, ["packages/x", "packages/x/a.mts", "packages/x/a.mts#f", "packages/x/b.mts", "packages/x/b.mts#f"])
    }

    func testKeysInPlanGathersEveryBlock() {
        let plan = "Intro\n\n```fd-arch\na.mts\n  + func f()\n```\n\ntext\n\n```fd-arch\nb.mts\n```\n"
        XCTAssertEqual(ArchOutline.keys(inPlan: plan), ["a.mts", "a.mts#f", "b.mts"])
        XCTAssertEqual(ArchOutline.keys(inPlan: "no blocks here"), [])
    }

    // MARK: - Counts

    func testCountsOfTheWholeSample() {
        XCTAssertEqual(parse(Self.sample).counts, ArchOutline.Counts(added: 19, removed: 5, modified: 14, moved: 2))
    }

    func testCountsUnderAnEntryExcludeItselfAndIncludeParamsAndCalls() throws {
        let o = parse(Self.sample)
        // params: +1 ~1 -1; calls: +2 -1 (the context call is not counted).
        XCTAssertEqual(try entry(o, "\(cache)#executeAction").counts, ArchOutline.Counts(added: 3, removed: 2, modified: 1))
        XCTAssertEqual(try entry(o, "\(cache)#ResourceCache").counts, ArchOutline.Counts(added: 2, removed: 1, modified: 1, moved: 1))
        XCTAssertEqual(try entry(o, "packages/server/src/net/retry.mts").counts, ArchOutline.Counts())
        XCTAssertEqual(o.roots[1].counts, ArchOutline.Counts(added: 2, modified: 2))
    }

    func testCountsSubscriptAndTotal() {
        let c = ArchOutline.Counts(added: 1, removed: 2, modified: 3, moved: 4)
        XCTAssertEqual([c[.added], c[.removed], c[.modified], c[.moved], c[.context]], [1, 2, 3, 4, 0])
        XCTAssertEqual(c.total, 10)
        XCTAssertTrue(ArchOutline.Counts().isEmpty)
    }

    // MARK: - Opening

    func testPackagesAndModulesOpenByDefaultAndSymbolsDoNot() throws {
        let o = parse(Self.sample)
        XCTAssertTrue(o.roots[0].opensByDefault)
        XCTAssertTrue(try entry(o, cache).opensByDefault)
        XCTAssertFalse(try entry(o, "\(cache)#executeAction").opensByDefault)
        XCTAssertTrue(parse("src/a.mts").roots[0].opensByDefault)
    }

    func testBranchIDsAreTheEntriesWithSomethingToOpen() throws {
        let o = parse("a.mts\n  * func f()\n    params:\n      + x: number\n  + const c")
        let ids = o.expandableIDs
        XCTAssertEqual(ids, [o.roots[0].id, o.roots[0].children[0].id])
        XCTAssertEqual(o.roots[0].children[0].branchIDs, [o.roots[0].children[0].id])
    }

    // MARK: - Filter (spec §3, §4)

    private func shownTexts(_ v: ArchOutline.Visibility, _ o: ArchOutline) -> [String] {
        var out: [String] = []
        func walk(_ es: [Entry]) { for e in es where v.isShown(e) { out.append(e.text); walk(e.contents) } }
        walk(v.roots)
        return out
    }

    func testNoFilterShowsEverythingAndTalliesEverything() {
        let o = parse(Self.sample)
        let v = o.visibility(ArchOutline.Filter())
        XCTAssertFalse(v.filter.isActive)
        XCTAssertEqual(v.tally, o.counts)
        XCTAssertEqual(v.roots, o.roots)
        XCTAssertTrue(v.opened.isEmpty)
        XCTAssertEqual(v.matches, v.shown)
        XCTAssertFalse(v.isEmpty)
    }

    func testTextFilterKeepsMatchesAndTheirAncestorsAsContext() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "paginate"))
        let texts = shownTexts(v, o)
        XCTAssertTrue(texts.contains("packages/server"))
        XCTAssertTrue(texts.contains(written(legacy)))
        XCTAssertTrue(texts.contains("paginate(action, params, max)"))
        XCTAssertTrue(texts.contains("Legacy.paginate()"))
        XCTAssertFalse(texts.contains("Paginator.parse()"), "Paginator is not paginate")
        XCTAssertFalse(texts.contains("packages/sdk"), "nothing under the sdk mentions paginate")
        XCTAssertFalse(texts.contains(written(defaults)))
        let server = try XCTUnwrap(v.roots.first)
        XCTAssertFalse(v.isMatch(server), "an ancestor is shown but is not a match")
        XCTAssertTrue(v.isShown(server))
        let legacyEntry = try entry(o, legacy)
        XCTAssertTrue(v.isMatch(legacyEntry))
    }

    func testTextFilterOpensAncestorsOfMatchesAndNothingElse() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "scope"))
        XCTAssertTrue(v.isOpened(o.roots[0]))
        XCTAssertTrue(v.isOpened(try entry(o, cache)))
        XCTAssertTrue(v.isOpened(try entry(o, "\(cache)#ResourceCache")))
        let invalidate = try entry(o, "\(cache)#ResourceCache.invalidate")
        XCTAssertTrue(v.isOpened(invalidate), "its parameter matches")
        XCTAssertFalse(v.isOpened(try XCTUnwrap(invalidate.paramChanges.first)))
        XCTAssertFalse(v.isOpened(o.roots[1]))
    }

    func testAMatchWithNoMatchingDescendantsStaysClosed() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "ResourceCache"))
        let rc = try entry(o, "\(cache)#ResourceCache")
        XCTAssertTrue(v.isMatch(rc))
        XCTAssertFalse(v.isOpened(rc))
        XCTAssertTrue(v.children(of: rc).isEmpty)
    }

    func testTheFilterMatchesTheCommentToo() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "ZOD"))
        let exec = try entry(o, "\(cache)#executeAction")
        XCTAssertTrue(v.isMatch(try XCTUnwrap(exec.paramChanges.first { $0.comment != nil })))
        XCTAssertEqual(v.tally, ArchOutline.Counts(modified: 1))
    }

    func testTheFilterIsCaseInsensitive() {
        let o = parse(Self.sample)
        XCTAssertEqual(o.visibility(.init(query: "PAGINATOR")).shown, o.visibility(.init(query: "paginator")).shown)
        XCTAssertFalse(o.visibility(.init(query: "PAGINATOR")).isEmpty)
    }

    func testAFunctionMatchesItsReturnType() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "PageResult"))
        XCTAssertTrue(v.isMatch(try entry(o, "\(cache)#executeAction")))
    }

    func testAnUnmatchedQueryShowsNothing() {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "websocket"))
        XCTAssertTrue(v.isEmpty)
        XCTAssertTrue(v.shown.isEmpty)
        XCTAssertEqual(v.tally, ArchOutline.Counts())
    }

    func testMarkChipsNarrowToThatKindOfChange() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(marks: [.removed]))
        XCTAssertEqual(v.tally, ArchOutline.Counts(removed: 5))
        let texts = shownTexts(v, o)
        XCTAssertTrue(texts.contains("legacy: boolean"))
        XCTAssertTrue(texts.contains("Legacy.paginate()"))
        XCTAssertTrue(texts.contains("flushAll()"))
        XCTAssertFalse(texts.contains("packages/sdk"))
        XCTAssertEqual(v.matches.count, 5, "only the removed entries match; the rest are ancestors")
    }

    func testMarkChipsCombineWithOr() {
        let o = parse(Self.sample)
        let v = o.visibility(.init(marks: [.removed, .moved]))
        XCTAssertEqual(v.tally, ArchOutline.Counts(removed: 5, moved: 2))
    }

    func testMarkChipsAndTextCombineWithAnd() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "paginate", marks: [.removed]))
        // Removed and mentioning paginate: legacy-paginate.mts, paginate(...), Legacy.paginate().
        XCTAssertEqual(v.tally, ArchOutline.Counts(removed: 3))
        XCTAssertFalse(shownTexts(v, o).contains("Paginator.parse()"), "added, so it is out")
        XCTAssertFalse(shownTexts(v, o).contains("flushAll()"), "removed, but does not mention paginate")
    }

    func testMarkChipsHideContextEntries() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(marks: [.added]))
        let exec = try entry(o, "\(cache)#executeAction")
        let ctx = try XCTUnwrap(exec.calls.first { $0.mark == .context })
        XCTAssertFalse(v.isShown(ctx))
    }

    func testScopeShowsCitedEntriesTheirDescendantsAndTheirAncestorsAsContext() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(scope: ["\(cache)#executeAction"]))
        let exec = try entry(o, "\(cache)#executeAction")
        XCTAssertEqual(v.roots.map(\.text), ["packages/server"])
        XCTAssertTrue(v.isMatch(exec))
        for e in exec.contents { XCTAssertTrue(v.isMatch(e), "\(e.text) is under a cited entry") }
        XCTAssertTrue(v.isShown(try entry(o, cache)))
        XCTAssertFalse(v.isMatch(try entry(o, cache)), "an ancestor of the cited entry is context")
        XCTAssertFalse(v.isShown(try entry(o, "\(cache)#ResourceCache")))
        XCTAssertFalse(v.isShown(o.roots[1]))
        XCTAssertEqual(v.tally, exec.counts + ArchOutline.Counts(modified: 1), "the cited entry's own change counts")
    }

    func testScopeCitingAModuleShowsEverythingUnderIt() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(scope: [paginator]))
        let pag = try entry(o, paginator)
        XCTAssertEqual(v.tally, pag.counts + ArchOutline.Counts(added: 1))
        XCTAssertEqual(v.children(of: pag).count, 5)
        XCTAssertFalse(v.isShown(try entry(o, defaults)))
    }

    func testScopeOfNoKeysShowsNothing() {
        let o = parse(Self.sample)
        let v = o.visibility(.init(scope: []))
        XCTAssertTrue(v.isEmpty)
        XCTAssertTrue(v.filter.isActive)
    }

    func testScopeWithAKeyThatMatchesNothingShowsNothing() {
        let o = parse(Self.sample)
        XCTAssertTrue(o.visibility(.init(scope: ["nope.mts#x", "src/gone.mts"])).isEmpty)
    }

    func testScopeAndTextAndMarksCombine() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "paginat", marks: [.added], scope: ["\(cache)#executeAction"]))
        XCTAssertEqual(v.tally, ArchOutline.Counts(added: 2), "Paginator.parse() and Paginator.execute()")
        XCTAssertFalse(v.isMatch(try entry(o, "\(cache)#executeAction")))
        XCTAssertTrue(v.isOpened(try entry(o, "\(cache)#executeAction")))
    }

    func testScopeOpensEverythingThatHoldsShownEntries() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(scope: ["\(cache)#executeAction"]))
        let exec = try entry(o, "\(cache)#executeAction")
        XCTAssertTrue(v.isOpened(exec))
        XCTAssertTrue(v.isOpened(o.roots[0]))
    }

    func testVisibilityListsTheShownParamsChildrenAndCalls() throws {
        let o = parse(Self.sample)
        let v = o.visibility(.init(query: "Legacy"))
        let exec = try entry(o, "\(cache)#executeAction")
        XCTAssertEqual(v.params(of: exec).map(\.text), ["legacy: boolean"])
        XCTAssertEqual(v.calls(of: exec).map(\.text), ["Legacy.paginate()"])
        XCTAssertTrue(v.hasContent(exec))
        XCTAssertFalse(v.hasContent(try XCTUnwrap(v.calls(of: exec).first)))
    }

    // MARK: - Highlight ranges

    func testRangesFindEveryCaseInsensitiveMatch() {
        let text = "Paginator.paginate(PAGINATION)"
        let hits = ArchOutline.ranges(of: "pagin", in: text).map { String(text[$0]) }
        XCTAssertEqual(hits, ["Pagin", "pagin", "PAGIN"])
    }

    func testRangesDoNotOverlapAndEmptyQueryHasNone() {
        XCTAssertEqual(ArchOutline.ranges(of: "aa", in: "aaaaa").count, 2)
        XCTAssertTrue(ArchOutline.ranges(of: "", in: "abc").isEmpty)
        XCTAssertTrue(ArchOutline.ranges(of: "x", in: "").isEmpty)
        XCTAssertTrue(ArchOutline.ranges(of: "x", in: "abc").isEmpty)
    }

    func testRangesAreInTheEntrysDisplayTextAndComment() throws {
        let o = parse(Self.sample)
        let e = try XCTUnwrap(try entry(o, "\(cache)#executeAction").calls.first { $0.comment != nil })
        XCTAssertEqual(e.textRanges(of: "paginator").map { String(e.text[$0]) }, ["Paginator"])
        XCTAssertEqual(e.commentRanges(of: "HANDLER").map { String(e.comment![$0]) }, ["handler"])
        XCTAssertTrue(try entry(o, cache).commentRanges(of: "x").isEmpty)
    }

    func testRangesMatchInAMovesNormalisedText() throws {
        let e = try only("> a.mts -> b.mts")
        XCTAssertEqual(e.textRanges(of: "→").count, 1)
    }
}

private extension Array where Element == ArchOutline.Segment {
    /// The expected segments with neighbouring text joined, as the parser joins them.
    func mergedText() -> [ArchOutline.Segment] {
        var out: [ArchOutline.Segment] = []
        for s in self {
            if case .text(let b) = s, case .text(let a)? = out.last { out[out.count - 1] = .text(a + b) } else { out.append(s) }
        }
        return out
    }
}
