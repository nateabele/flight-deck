import XCTest
@testable import FleetKit

/// The entry-key rule exists twice: `ArchOutline` here (the reference) and `PlanArchKeys` in IntakeKit,
/// which cannot import FleetKit. The two test bundles cannot see each other either, so they meet in a
/// file: `Fixtures/Arch/key-corpus.json` holds a fixed corpus of seeded random blocks and the keys the
/// reference reads from each. This test proves the file is what the generator and `ArchOutline`
/// produce; IntakeKit's `PlanArchKeysCorpusTests` proves `PlanArchKeys` reads the same keys from it.
/// Both run in the logic lane. Regenerate after a deliberate rule change with
/// `TEST_RUNNER_FD_ARCH_REGEN=1 FD_TEST_FILTER=ArchKeyCorpusTests ./scripts/test-logic.sh`.
final class ArchKeyCorpusTests: XCTestCase {
    /// SplitMix64: a fixed, portable sequence.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
    }

    private static let marks = ["", "", "", "+ ", "+ ", "- ", "* ", "* ", "> ", "? ", "+", "-  ", "~ "]
    private static let heads = [
        "func f(a, b)", "func g()", "function h(x: number)", "class Foo", "class Bar", "method Foo.bar(x)", "method baz()", "type T = string",
        "interface I", "enum E", "struct S", "protocol P", "extension X", "trait Tr", "impl Im", "const MAX: number = 3", "let l", "var v",
        "init(x)", "field f: number", "case c", "func", "func\tbad()", "class",
        "a.mts", "src/y/z.ts", "packages/x", "packages/y/", "/lead.ts", "v1.", ".hidden", "sub dir/a.ts", "pkg", "Package.swift",
        "params:", "params:", "calls:", "calls:", "returns: A \u{2192} B", "returns: C", "returns: D -> E", "returns:",
        "total?: number", "t: A \u{2192} B", "t: A -> B", "cb: (x: X) -> void", "o: { a: number } \u{2192} { a: string }",
        "X.y()", "Z.w(1, 2)", "a \u{2192} b", "a -> b", "old \u{2192} new", "src/http/r.mts \u{2192} src/net/r.mts", "x", "\u{00E9}t\u{00E9}.ts", "+ func nested()",
    ]
    private static let comments = ["", "", "", "", " \u{2014} note", " -- note", " \u{2014} a -- b", " -- a \u{2014} b", " \u{2014} "]

    /// `count` blocks from a seeded generator: same seed, same blocks, on every machine.
    static func bodies(count: Int, seed: UInt64) -> [String] {
        var rng = Random(state: seed)
        return (0..<count).map { _ in
            var lines: [String] = []
            var indent = 0
            for _ in 0..<(1 + rng.below(14)) {
                indent = max(0, indent + rng.pick([-4, -2, -2, 0, 0, 0, 2, 2, 2, 2, 4, 1, -1]))
                if rng.below(40) == 0 { lines.append(""); continue }
                let pad = rng.below(12) == 0
                    ? String(repeating: "\t", count: indent / 4) + String(repeating: " ", count: indent % 4)
                    : String(repeating: " ", count: indent)
                lines.append(pad + rng.pick(marks) + rng.pick(heads) + rng.pick(comments) + (rng.below(30) == 0 ? "   " : ""))
            }
            return lines.joined(separator: rng.below(25) == 0 ? "\r\n" : "\n")
        }
    }

    static let count = 1500, seed: UInt64 = 0xA2C4_0001

    /// The corpus file's bytes: one `{"b": body, "k": [keys]}` per line, keys sorted, as `ArchOutline` reads them.
    static func corpusFile() throws -> Data {
        let rows = try bodies(count: count, seed: seed).map { body -> String in
            let row: [String: Any] = ["b": body, "k": ArchOutline.parse(body).keys.sorted()]
            return String(decoding: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self)
        }
        return Data(("[\n" + rows.joined(separator: ",\n") + "\n]\n").utf8)
    }

    private var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("FlightDeckTests/Fixtures/Arch/key-corpus.json")
    }

    func testTheCorpusFileIsWhatTheGeneratorAndTheReferenceProduce() throws {
        let expected = try Self.corpusFile()
        if ProcessInfo.processInfo.environment["FD_ARCH_REGEN"] == "1" {
            try expected.write(to: fixtureURL, options: .atomic)
            return
        }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "key-corpus", withExtension: "json", subdirectory: "Fixtures/Arch"))
        XCTAssertEqual(try Data(contentsOf: url), expected, "key-corpus.json is stale: regenerate it (see this class's doc)")
    }

    func testTheCorpusIsVariedEnoughToMeanSomething() throws {
        let rows = try JSONSerialization.jsonObject(with: Self.corpusFile()) as? [[String: Any]] ?? []
        XCTAssertEqual(rows.count, Self.count)
        let keyed = rows.filter { !(($0["k"] as? [String]) ?? []).isEmpty }.count
        XCTAssertGreaterThan(keyed, Self.count / 3, "most blocks should have keys")
        let hash = rows.filter { (($0["k"] as? [String]) ?? []).contains { $0.contains("#") } }.count
        XCTAssertGreaterThan(hash, Self.count / 5, "and many should have symbol keys")
        XCTAssertGreaterThan(rows.filter { (($0["b"] as? String) ?? "").contains("\r\n") }.count, 20)
    }
}
