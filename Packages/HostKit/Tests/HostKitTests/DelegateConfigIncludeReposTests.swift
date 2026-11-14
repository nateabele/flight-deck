import XCTest
@testable import HostKit

/// `include_repos` in `delegate.toml`: companion repos every run of the project (top level) or
/// of one recipe takes along.
final class DelegateConfigIncludeReposTests: XCTestCase {
    func testTopLevelAndRecipeIncludeRepos() throws {
        let result = try DelegateConfigParser.parse(#"""
        include = [".env"]
        include_repos = ["../jsengine", "../x:vendor/x"]

        [recipe.test]
        run = "mix test"
        include_repos = ["../other"]
        """#)
        XCTAssertEqual(result.warnings, [])
        XCTAssertEqual(result.config.includeRepos, ["../jsengine", "../x:vendor/x"])
        XCTAssertEqual(result.config.recipes["test"]?.includeRepos, ["../other"])
        XCTAssertEqual(result.config.include, [".env"], "include is its own key")
        XCTAssertEqual(result.config.validate(), [])
    }

    func testAbsentMeansNone() throws {
        let config = try DelegateConfigParser.parse("[recipe.a]\nrun = \"x\"\n").config
        XCTAssertEqual(config.includeRepos, [])
        XCTAssertEqual(config.recipes["a"]?.includeRepos, [])
    }

    func testWrongTypeIsAnErrorNamingItsLine() {
        for (text, line) in [("include_repos = \"../x\"", 1), ("[recipe.a]\nrun = \"x\"\ninclude_repos = [1]", 3)] {
            XCTAssertThrowsError(try DelegateConfigParser.parse(text), text) { error in
                let issue = error as? DelegateConfigIssue
                XCTAssertEqual(issue?.line, line, text)
                XCTAssertTrue(issue?.message.contains("include_repos") == true || issue?.message.contains("array") == true, "\(issue as Any)")
            }
        }
    }

    /// `recipe check` finds a bad entry before a run does.
    func testValidateFlagsBadEntries() throws {
        let config = try DelegateConfigParser.parse(#"""
        include_repos = ["../ok", "../x:/abs", ":vendor", ""]

        [recipe.t]
        run = "x"
        include_repos = ["../y:a/../b"]
        """#).config
        let issues = config.validate()
        XCTAssertEqual(issues.filter { $0.severity == .error }.count, 4, "\(issues)")
        XCTAssertTrue(issues.contains { $0.message.contains("include_repos") && $0.message.contains("/abs") }, "\(issues)")
        XCTAssertTrue(issues.contains { $0.message.contains("recipe.t.include_repos") }, "\(issues)")
    }

    func testRecipeWriterKeepsIncludeReposRoundTripping() throws {
        let recipe = Recipe(run: "mix test", includeRepos: ["../jsengine", "../x:vendor/x"])
        let text = try RecipeWriter.add(name: "t", recipe: recipe, to: "")
        XCTAssertTrue(text.contains(#"include_repos = ["../jsengine", "../x:vendor/x"]"#), text)
        XCTAssertEqual(try DelegateConfigParser.parse(text).config.recipes["t"], recipe)
    }

    func testCompanionSpecParsing() throws {
        XCTAssertEqual(try CompanionSpec.parse("../jsengine"), CompanionSpec(path: "../jsengine"))
        XCTAssertEqual(try CompanionSpec.parse("../x:vendor/x"), CompanionSpec(path: "../x", dest: "vendor/x"))
        XCTAssertEqual(try CompanionSpec.parse("/Users/a/b:../b"), CompanionSpec(path: "/Users/a/b", dest: "../b"))
        for bad in ["", ":d", "p:"] {
            XCTAssertThrowsError(try CompanionSpec.parse(bad), bad) {
                XCTAssertEqual(($0 as? SyncError)?.code, "invalid_include_repo")
            }
        }
    }
}
