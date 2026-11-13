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

    /// Codex, gemini and OpenCode can't confine a write to one folder by path in a thread turn,
    /// so they are refused rather than given a writable sandbox rooted at the user's repo.
    func testAgentsThatCantConfineWritesAreRefused() {
        for agent in [AgentID.codex, .gemini, .opencode, .grok] {
            XCTAssertFalse(HeadlessCommand.threadConfinesWrites(agent))
            XCTAssertThrowsError(try HeadlessCommand.build(req(agent, .threadWrite(Self.draft)), home: Self.noHome), "\(agent)") {
                XCTAssertEqual($0 as? HeadlessCommand.HeadlessCommandError, .writesNotConfinable(agent))
            }
        }
        XCTAssertTrue(HeadlessCommand.threadConfinesWrites(.claude))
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

    /// A1-1: grok is not offered visuals until a live probe shows its write is confined; when it
    /// is, its job runs from the draft, so neither cwd approval nor a repo config reaches the repo.
    func testGrokIsRefusedUntilProvenAndRunsFromTheDraft() {
        XCTAssertFalse(HeadlessCommand.threadConfinesWrites(.grok))
        XCTAssertThrowsError(try HeadlessCommand.build(req(.grok, .threadWrite(Self.draft)), home: Self.noHome))
    }

    /// A1-5: an empty effort is left out, as the grok and OpenCode arms already do: claude rejects
    /// `--effort ""`, and Haiku takes no effort at all.
    func testAnEmptyEffortIsLeftOut() throws {
        var r = req(.claude, .threadWrite(Self.draft))
        r.effort = ""
        XCTAssertFalse(try HeadlessCommand.build(r, home: Self.noHome).arguments.contains("--effort"))
        XCTAssertTrue(try HeadlessCommand.build(req(.claude, .threadWrite(Self.draft)), home: Self.noHome).arguments.contains("--effort"))
    }

    /// A1-12: a draft under a linked folder gets a rule for the resolved path as well.
    func testTheDraftRuleNamesTheResolvedPathToo() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fd-draft-link-\(UUID().uuidString)")
        let real = tmp.appendingPathComponent("real/draft-1", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createSymbolicLink(at: tmp.appendingPathComponent("link"), withDestinationURL: tmp.appendingPathComponent("real"))
        let rules = HeadlessCommand.claudeDraftWriteRules(tmp.appendingPathComponent("link/draft-1"))
        XCTAssertTrue(rules.contains("Write(/\(tmp.path)/link/draft-1/**)"), "\(rules)")
        XCTAssertTrue(rules.contains { $0.hasPrefix("Write(//private") && $0.hasSuffix("/real/draft-1/**)") }, "\(rules)")
        XCTAssertEqual(rules.count, 4)
    }
}
