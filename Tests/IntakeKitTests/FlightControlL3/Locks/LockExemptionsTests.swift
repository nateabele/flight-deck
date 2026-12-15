import XCTest
@testable import IntakeKit

final class LockExemptionsTests: XCTestCase {
    private func exempt(_ p: String, extra: [String] = [], files: Set<String> = []) -> Bool {
        LockExemptions.isExempt(p, extra: extra, exists: { files.contains($0) })
    }

    func testBeadsFolder() {
        XCTAssertTrue(exempt(".beads/issues.jsonl"))
        XCTAssertTrue(exempt(".beads/a/b.db"))
        XCTAssertFalse(exempt("beads/issues.jsonl"))
    }

    func testLockfilesAnywhere() {
        for n in ["Package.resolved", "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "Cargo.lock",
                  "mix.lock", "go.sum", "Gemfile.lock", "poetry.lock", "uv.lock", "composer.lock"] {
            XCTAssertTrue(exempt(n), n)
            XCTAssertTrue(exempt("deep/dir/\(n)"), n)
        }
        XCTAssertFalse(exempt("package.json"))
        XCTAssertFalse(exempt("project.yml"))
        XCTAssertFalse(exempt("Package.swift"))
        XCTAssertFalse(exempt("notes/yarn.lock.md"))
    }

    func testXcodeprojOnlyWhenGenerated() {
        XCTAssertTrue(exempt("App.xcodeproj/project.pbxproj", files: ["project.yml"]))
        XCTAssertTrue(exempt("App.xcodeproj/project.pbxproj", files: ["Project.swift"]))
        XCTAssertFalse(exempt("App.xcodeproj/project.pbxproj"))
        XCTAssertTrue(exempt("apps/x/App.xcodeproj/project.pbxproj", files: ["apps/x/project.yml"]))
        XCTAssertFalse(exempt("apps/x/App.xcodeproj/project.pbxproj", files: ["project.yml"]))
    }

    func testExtraGlobs() {
        XCTAssertTrue(exempt("gen/out.txt", extra: ["gen/**"]))
        XCTAssertTrue(exempt("a.txt", extra: ["a.txt"]))
        XCTAssertFalse(exempt("src/out.txt", extra: ["gen/**"]))
    }
}
