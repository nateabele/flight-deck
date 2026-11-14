import XCTest
import IntakeKit
@testable import FlightDeck

/// An intake's header names it by a title a model wrote (`Intake.title`), not by the first clause
/// of whatever was typed ("I want to build a platform for my company that allows them to…").
@MainActor
final class IntakeServiceTitleTests: XCTestCase {
    private final class TitleRunner: HeadlessRunner, @unchecked Sendable {
        private(set) var commands: [[String]] = []
        let reply: String
        init(_ reply: String) { self.reply = reply }
        func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
                 cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
            commands.append(command.arguments)
            let msg = try JSONSerialization.data(withJSONObject: ["type": "item.completed",
                                                                 "item": ["type": "agent_message", "text": reply]])
            return (Data((#"{"type":"thread.started","thread_id":"T1"}"# + "\n" + String(decoding: msg, as: UTF8.self) + "\n").utf8), "", 0)
        }
    }

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeServiceTitleTests-\(UUID())", isDirectory: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func service(with intakes: [Intake]) throws -> IntakeService {
        let store = IntakeStore(root: root)
        for i in intakes { try store.save(i) }
        return IntakeService(store: store, triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                             inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<2000 where !condition() { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(condition(), "timed out")
    }

    /// Intakes from before titles are titled once the app hands the service its runner.
    func testAnUntitledIntakeIsTitledWhenTheRunnerArrives() async throws {
        let old = Intake(projectPath: "/p", intent: "I want to build a platform for my company that allows them to OAuth-connect tools.")
        let svc = try service(with: [old])
        XCTAssertNil(svc.intake(old.id)?.title)
        let runner = TitleRunner(#"{"title":"  \"Field OAuth Tool Platform.\" "}"#)
        svc.titleHeadless = runner
        try await until { svc.intake(old.id)?.title != nil }
        XCTAssertEqual(svc.intake(old.id)?.title, "Field OAuth Tool Platform")
        XCTAssertEqual(try IntakeStore(root: root).load(id: old.id).title, "Field OAuth Tool Platform",
                       "the title is saved with the intake")
        let args = try XCTUnwrap(runner.commands.first)
        XCTAssertTrue(args.contains { $0.contains("OAuth-connect tools") }, "the prompt carries the request")
        XCTAssertEqual(runner.commands.count, 1)
    }

    func testATitledOrDiscardedIntakeIsLeftAlone() async throws {
        var titled = Intake(projectPath: "/p", intent: "Fix the flicker")
        titled.title = "Resize Flicker Fix"
        var gone = Intake(projectPath: "/p", intent: "Something old")
        gone.state = .discarded
        let svc = try service(with: [titled, gone])
        let runner = TitleRunner(#"{"title":"Other"}"#)
        svc.titleHeadless = runner
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(runner.commands.isEmpty)
        XCTAssertEqual(svc.intake(titled.id)?.title, "Resize Flicker Fix")
    }

    func testCleanTitle() {
        XCTAssertEqual(IntakeService.cleanTitle(" 'Offline  Check-in\nSync.' "), "Offline Check-in Sync")
        XCTAssertNil(IntakeService.cleanTitle(" \"\" "))
        let long = String(repeating: "Word ", count: 40)
        XCTAssertEqual(IntakeService.cleanTitle(long)?.count, IntakeTitle.limit)
    }

    func testTheTitleTurnUsesACheapModel() {
        XCTAssertEqual(IntakeService.titleSettings(TriageSettings(agent: .claude, model: "opus", effort: "high")).model, "haiku")
        XCTAssertEqual(IntakeService.titleSettings(TriageSettings(agent: .codex, model: "m1", effort: "high")).effort, "low")
    }

    /// An intake saved before titles decodes with none, and the header falls back to its request.
    func testATitleRoundTripsAndAnOldIntakeHasNone() throws {
        var i = Intake(projectPath: "/p", intent: "Build a scheduling platform. Technicians start from a depot.")
        let old = try IntakeJSON.decoder.decode(Intake.self, from: IntakeJSON.encoder.encode(i))
        XCTAssertNil(old.title)
        XCTAssertEqual(IntakeTitle(intake: old).title, "Build a scheduling platform")
        i.title = "Technician Scheduling Platform"
        let back = try IntakeJSON.decoder.decode(Intake.self, from: IntakeJSON.encoder.encode(i))
        XCTAssertEqual(back.title, "Technician Scheduling Platform")
        let parts = IntakeTitle(intake: back)
        XCTAssertEqual(parts.title, "Technician Scheduling Platform")
        XCTAssertEqual(parts.rest, "Build a scheduling platform. Technicians start from a depot.", "the whole request runs on after it")
        XCTAssertFalse(parts.isWhole)
    }
}
