import XCTest
import IntakeKit

/// `PlanArchKeys` against the shared corpus (`Fixtures/Arch/key-corpus.json`): seeded random blocks and
/// the keys FleetKit's `ArchOutline` reads from each. `ArchKeyCorpusTests` (FleetKit) proves the file is
/// the reference's output, so this proves the two copies of the key rule agree, in the logic lane.
final class PlanArchKeysCorpusTests: XCTestCase {
    func testPlanArchKeysReadsTheSameKeysAsTheReferenceFromEveryCorpusBlock() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "key-corpus", withExtension: "json", subdirectory: "Fixtures/Arch"))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertGreaterThan(rows.count, 1000)
        var wrong = 0
        for row in rows {
            let body = try XCTUnwrap(row["b"] as? String)
            let expected = Set(try XCTUnwrap(row["k"] as? [String]))
            let got = PlanArchKeys.keys(in: "```fd-arch\n\(body)\n```")
            if got != expected {
                wrong += 1
                if wrong <= 5 { XCTFail("keys differ for\n\(body.debugDescription)\nPlanArchKeys: \(got.sorted())\nArchOutline: \(expected.sorted())") }
            }
        }
        XCTAssertEqual(wrong, 0)
    }
}
