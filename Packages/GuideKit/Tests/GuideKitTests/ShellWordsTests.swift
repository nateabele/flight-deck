import XCTest
@testable import GuideKit

final class ShellWordsTests: XCTestCase {
    func testSplitsWordsAndStripsQuotes() {
        XCTAssertEqual(ShellWords.pipelines(#"rm -rf "/" 'a b' c\ d"#), [[["rm", "-rf", "/", "a b", "c d"]]])
    }

    func testListOperatorsStartNewPipelinesAndPipesJoinCommands() {
        XCTAssertEqual(ShellWords.pipelines("a; b && c || d & e\nf"), [[["a"]], [["b"]], [["c"]], [["d"]], [["e"]], [["f"]]])
        XCTAssertEqual(ShellWords.pipelines("a | b | c; d"), [[["a"], ["b"], ["c"]], [["d"]]])
    }

    func testOperatorsInsideQuotesAreWords() {
        XCTAssertEqual(ShellWords.pipelines(#"echo "a; b" 'c | d'"#), [[["echo", "a; b", "c | d"]]])
    }

    func testBackslashNewlineContinuesTheCommand() {
        XCTAssertEqual(ShellWords.pipelines("git push \\\n--force"), [[["git", "push", "--force"]]])
    }

    func testAnEmptyQuotedWordIsKept() {
        XCTAssertEqual(ShellWords.pipelines("rm -rf \"\""), [[["rm", "-rf", ""]]])
    }
}
