import XCTest
import IntakeKit

/// `HeadlessAccess.threadWrite` (spec §5, wave 2): a thread turn that makes a visual reads as a
/// `.threadRead` turn does and writes only into its draft folder. Only adapters that can scope a
/// write by path get it; the rest are refused, never handed a looser grant.
final class HeadlessThreadWriteTests: XCTestCase {
    static let noHome = URL(fileURLWithPath: "/nonexistent-fd-home")
    static let draft = URL(fileURLWithPath: "/intake/visuals/flow/draft-1", isDirectory: true)

    private func req(_ agent: AgentID, _ access: HeadlessAccess) -> HeadlessRequest {
        HeadlessRequest(agent: agent, model: agent == .gemini ? "gemini-3-pro" : "m", effort: "high",
                        cwd: URL(fileURLWithPath: "/repo"),
                        readableDirs: [URL(fileURLWithPath: "/intake/threads/t/workspace")], prompt: "P",
                        schemaFile: URL(fileURLWithPath: "/schema.json"), schemaJSON: "{}", resumeSessionID: "s",
                        access: access)
    }

    private func value(after flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }

    /// Claude: Write and Edit exist, and the only rules that allow them name the draft by its
    /// absolute path (`//`); `dontAsk` denies every other write, the repo's included.
    func testClaudeMayWriteOnlyUnderTheDraft() throws {
        let args = try HeadlessCommand.build(req(.claude, .threadWrite(Self.draft)), home: Self.noHome).arguments
        XCTAssertEqual(value(after: "--tools", in: args), "Read Grep Glob Bash Write Edit")
        XCTAssertEqual(value(after: "--permission-mode", in: args), "dontAsk")
        let allowed = try XCTUnwrap(value(after: "--allowedTools", in: args)).split(separator: " ").map(String.init)
        XCTAssertTrue(allowed.contains("Write(//intake/visuals/flow/draft-1/**)"), "\(allowed)")
        XCTAssertTrue(allowed.contains("Edit(//intake/visuals/flow/draft-1/**)"), "\(allowed)")
        let writes = allowed.filter { $0.hasPrefix("Write") || $0.hasPrefix("Edit") }
        XCTAssertEqual(writes.count, 2, "no other write rule: \(writes)")
        XCTAssertTrue(allowed.joined(separator: " ").contains(HeadlessCommand.claudeThreadReadTools), "the thread's reads are unchanged")
        let denied = try XCTUnwrap(value(after: "--disallowedTools", in: args))
        XCTAssertTrue(denied.contains("Bash(find *-delete*)") && denied.contains("NotebookEdit"), denied)
        let dirs = args.indices.filter { args[$0] == "--add-dir" }.map { args[$0 + 1] }
        XCTAssertEqual(dirs, ["/intake/threads/t/workspace", "/intake/visuals/flow/draft-1"])
        XCTAssertTrue(args.contains("--restricted"))
        XCTAssertEqual(value(after: "--resume", in: args), "s", "the thread's own session")
    }

    /// Grok: the integrator's edit tools, allowed only under the draft, and still no shell.
    func testGrokMayEditOnlyUnderTheDraft() throws {
        let args = try HeadlessCommand.build(req(.grok, .threadWrite(Self.draft)), home: Self.noHome).arguments
        XCTAssertEqual(value(after: "--tools", in: args), HeadlessCommand.grokWriteTools)
        XCTAssertEqual(value(after: "--allow", in: args), "Edit(/intake/visuals/flow/draft-1/**)")
        XCTAssertEqual(args.filter { $0 == "--allow" }.count, 1)
        let denies = args.indices.filter { args[$0] == "--deny" }.map { args[$0 + 1] }
        XCTAssertTrue(denies.contains("Bash"))
        XCTAssertEqual(value(after: "--permission-mode", in: args), "dontAsk")
    }

    /// Codex, gemini and OpenCode can't confine a write to one folder by path in a thread turn,
    /// so they are refused rather than given a writable sandbox rooted at the user's repo.
    func testAgentsThatCantConfineWritesAreRefused() {
        for agent in [AgentID.codex, .gemini, .opencode] {
            XCTAssertFalse(HeadlessCommand.threadConfinesWrites(agent))
            XCTAssertThrowsError(try HeadlessCommand.build(req(agent, .threadWrite(Self.draft)), home: Self.noHome), "\(agent)") {
                XCTAssertEqual($0 as? HeadlessCommand.HeadlessCommandError, .writesNotConfinable(agent))
            }
        }
        XCTAssertTrue(HeadlessCommand.threadConfinesWrites(.claude))
        XCTAssertTrue(HeadlessCommand.threadConfinesWrites(.grok))
    }

    /// A thread turn that makes no visual is exactly `.threadRead`: a turn request with no
    /// `writable` builds the argv it always did.
    func testAnOrdinaryTurnIsStillReadOnly() throws {
        let read = try HeadlessCommand.build(req(.claude, .threadRead), home: Self.noHome).arguments
        XCTAssertEqual(value(after: "--tools", in: read), "Read Grep Glob Bash")
        XCTAssertFalse(read.joined(separator: " ").contains("Write("))
    }

    /// Images: only claude's headless Read is known to open a PNG (spec §11).
    func testOnlyClaudeReadsImages() {
        XCTAssertTrue(HeadlessCommand.readsImages(.claude))
        for agent in [AgentID.codex, .grok, .gemini, .opencode] { XCTAssertFalse(HeadlessCommand.readsImages(agent)) }
    }
}
