import XCTest
@testable import IntakeKit

/// A recycled name makes a dead agent's in-progress task look live, so what matters here is that
/// `pick` never returns a taken name, whatever the random source says.
final class AgentNamesTests: XCTestCase {
    private func matchesTwoWords(_ name: String) -> Bool {
        name.range(of: "^[A-Z][a-z]+[A-Z][a-z]+$", options: .regularExpression) != nil
    }

    func testTwoThousandPicksAreDistinctPairsOfWords() {
        var rng = SystemRandomNumberGenerator()
        var taken: Set<String> = []
        for _ in 0..<2_000 {
            let name = AgentNames.pick(taken: taken, using: &rng)
            XCTAssertTrue(matchesTwoWords(name), name)
            XCTAssertTrue(taken.insert(name).inserted, "\(name) was given out twice")
        }
        XCTAssertEqual(taken.count, 2_000)
    }

    /// Every pair has its own spelling, whatever its case: two pairs that read the same would be one name.
    func testTheWordsMakeAtLeastFiftyByFiftyDistinctNames() {
        XCTAssertGreaterThanOrEqual(AgentNames.first.count, 50)
        XCTAssertGreaterThanOrEqual(AgentNames.second.count, 50)
        let all = AgentNames.pairs
        XCTAssertEqual(all.count, AgentNames.first.count * AgentNames.second.count)
        XCTAssertEqual(Set(all.map { $0.lowercased() }).count, all.count)
        XCTAssertEqual(all.filter { !matchesTwoWords($0) }, [])
    }

    /// With two names left, one of them taken in another case, only the other can come back.
    func testATakenNameInAnotherCaseIsTaken() {
        var rng = SystemRandomNumberGenerator()
        var taken = Set(AgentNames.pairs)
        XCTAssertNotNil(taken.remove("CopperDuck"), "the fixture needs a name the lists can make")
        XCTAssertNotNil(taken.remove("RedOtter"), "the fixture needs a name the lists can make")
        taken.insert("copperduck")
        for _ in 0..<20 { XCTAssertEqual(AgentNames.pick(taken: taken, using: &rng), "RedOtter") }
    }

    func testEveryPairTakenAddsANumberAndStaysUnique() {
        var rng = SystemRandomNumberGenerator()
        var taken = Set(AgentNames.pairs)
        for _ in 0..<20 {
            let name = AgentNames.pick(taken: taken, using: &rng)
            XCTAssertTrue(name.last?.isNumber == true, name)
            XCTAssertTrue(taken.insert(name).inserted, "\(name) was given out twice")
        }
    }

    /// A source that always says the same thing still gets a new name each time.
    func testAStuckRandomSourceNeverRepeatsAName() {
        // Not 0: `Int.random` draws again after one, so a source stuck there hangs it.
        struct Stuck: RandomNumberGenerator { mutating func next() -> UInt64 { 1 } }
        var rng = Stuck()
        var taken: Set<String> = []
        for _ in 0..<200 { taken.insert(AgentNames.pick(taken: taken, using: &rng)) }
        XCTAssertEqual(taken.count, 200)
    }
}
