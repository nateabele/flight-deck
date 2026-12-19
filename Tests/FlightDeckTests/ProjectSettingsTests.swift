// Tests/FlightDeckTests/ProjectSettingsTests.swift
import XCTest
import IntakeKit
@testable import FlightDeck

final class ProjectSettingsTests: XCTestCase {
    /// The reason for the `CodingKeyRepresentable` conformance: without it Swift encodes an
    /// enum-keyed dictionary as a flat alternating array, which is unreadable on disk and
    /// breaks the "raw values are a storage format" contract on `AgentID`.
    func testAgentKeyedDictionariesEncodeAsObjects() throws {
        let settings = ProjectSettings(defaultAgent: .codex, accounts: [.claude: .account(UUID())], options: [:])
        let json = try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(settings)
        ) as? [String: Any]
        XCTAssertNotNil((json?["accounts"] as? [String: Any])?["claude"])
    }

    func testEmptinessIgnoresPresentButEmptyOptions() {
        var settings = ProjectSettings()
        XCTAssertTrue(settings.isEmpty)
        settings.options[.claude] = .claude(FlagSet())
        XCTAssertTrue(settings.isEmpty, "an empty FlagSet is not an override")
        settings.options[.claude] = .claude(FlagSet(values: ["--model": .value("opus")]))
        XCTAssertFalse(settings.isEmpty)
    }

    func testEmptinessSeesADefaultAgentAndAnAccount() {
        XCTAssertFalse(ProjectSettings(defaultAgent: .claude).isEmpty)
        XCTAssertFalse(ProjectSettings(accounts: [.codex: .account(UUID())]).isEmpty)
    }

    func testCodexMergeInheritsNilFieldsAndOverridesSetOnes() {
        let global = CodexThreadOptions(model: "gpt-5", sandbox: "read-only", addDirs: ["/g"])
        let project = CodexThreadOptions(sandbox: "workspace-write")
        let merged = CodexThreadOptions.merge(global: global, project: project)
        XCTAssertEqual(merged.model, "gpt-5")
        XCTAssertEqual(merged.sandbox, "workspace-write")
        XCTAssertEqual(merged.addDirs, ["/g"], "an empty project list inherits rather than clearing")
    }

    func testCodexMergeReplacesAddDirsWhenTheProjectSetsThem() {
        let merged = CodexThreadOptions.merge(
            global: CodexThreadOptions(addDirs: ["/g"]), project: CodexThreadOptions(addDirs: ["/p"])
        )
        XCTAssertEqual(merged.addDirs, ["/p"])
    }

    func testTheApprovalSurvivesARoundTrip() throws {
        let settings = ProjectSettings(laneCommandsApproved: "abc123")
        XCTAssertFalse(settings.isEmpty, "an approval is a stored choice")
        let back = try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(back.laneCommandsApproved, "abc123")
        var stopped = ProjectSettings()
        stopped.laneCommandsFinishing = "abc123"
        XCTAssertFalse(stopped.isEmpty, "branches that exist still need it")
        XCTAssertEqual(try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(stopped)).laneCommandsFinishing, "abc123")
        XCTAssertNil(try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(ProjectSettings())).laneCommandsApproved)
    }

    func testTheChoiceOfBranchesBesideWorktreesSurvivesARoundTrip() throws {
        let settings = ProjectSettings(lanesBesideWorktrees: true)
        XCTAssertFalse(settings.isEmpty, "a choice is kept")
        XCTAssertEqual(try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(settings)).lanesBesideWorktrees, true)
        XCTAssertNil(try JSONDecoder().decode(ProjectSettings.self, from: JSONEncoder().encode(ProjectSettings())).lanesBesideWorktrees)
    }
}
