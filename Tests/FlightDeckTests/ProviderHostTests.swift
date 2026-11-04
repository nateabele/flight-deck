import HostKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// `ProviderHost` (wave 2): the catalogue ThreadRunner's agents choose kinds from, with every
/// unavailable kind's reason, and a generator run through the real `ProviderSandbox`. The bundled
/// provider folders pass `provider check`.
final class ProviderHostTests: XCTestCase {
    private var tmp: URL!
    private var repo: URL!
    private var user: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderHostTests-\(UUID().uuidString)")
        repo = tmp.appendingPathComponent("repo", isDirectory: true)
        user = tmp.appendingPathComponent("user", isDirectory: true)
        for dir in [repo!, user!] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func provider(in root: URL, id: String, kind: String, generator: String? = nil, contract: Int = 1,
                          output: String = "svg", entry: String = "out.svg", files: [(String, String)] = [],
                          executable: [String] = []) throws {
        let folder = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("kinds"), withIntermediateDirectories: true)
        var toml = """
        id = "\(id)"
        name = "\(id)"
        version = "2.0.0"
        contract = \(contract)

        [[kind]]
        id = "\(kind)"
        summary = "A \(kind)"
        output = "\(output)"
        entry = "\(entry)"
        cost = { seconds = 30, tokens = 8000 }
        instructions = "kinds/\(kind).md"

        """
        if let generator { toml += "[generator]\ncommand = \(generator)\ntimeout = \"30s\"\n" }
        try Data(toml.utf8).write(to: folder.appendingPathComponent("provider.toml"))
        try Data("Draw a \(kind).".utf8).write(to: folder.appendingPathComponent("kinds/\(kind).md"))
        for (path, text) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if executable.contains(path) { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        }
    }

    private func host(disabled: Set<String> = [], canvas: (any CanvasCompMaking)? = nil, agentComps: Bool = AgentComps.available) -> ProviderHost {
        let registry = ProviderRegistry(userRoot: user, bundledRoot: ProviderHost.bundledRoot(),
                                        trustStore: ProviderTrustStore(directory: tmp.appendingPathComponent("trust")))
        return ProviderHost(registry: registry, disabled: { disabled },
                            sandbox: ProviderSandbox(snapshotRoot: tmp.appendingPathComponent("runs"), killGrace: 0.5),
                            canvas: canvas, agentComps: agentComps)
    }

    // MARK: - The catalogue

    /// The bundled providers ship in the test bundle the way they ship in the app, and every
    /// Mermaid kind and the SVG fallback are offered.
    func testTheBundledProvidersAreOffered() throws {
        let offers = host().kinds(repo: repo)
        XCTAssertEqual(Set(offers.filter { $0.providerID == "fd.diagram.mermaid" }.map(\.kind)),
                       ["diagram.sequence", "diagram.component", "diagram.flow", "diagram.state", "diagram.er"])
        let svg = try XCTUnwrap(offers.first { $0.kind == "diagram.svg" })
        XCTAssertEqual(svg.providerID, "fd.diagram.svg")
        XCTAssertNil(svg.unavailable)
        let sequence = try XCTUnwrap(offers.first { $0.kind == "diagram.sequence" })
        XCTAssertEqual(sequence.output, "mermaid")
        XCTAssertEqual(sequence.entry, "diagram.mmd")
        XCTAssertEqual(sequence.cost, StructuredQuestion.Cost(seconds: 20, tokens: 6000))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(sequence.instructions)))
        XCTAssertFalse(sequence.hasGenerator)
    }

    /// Unavailable kinds are listed with why: a repo generator nobody approved, a newer
    /// contract, the person's off switch, and a canvas kind on a build with no comp maker.
    func testUnavailableKindsCarryTheirReason() throws {
        let gate = repo.appendingPathComponent(ProviderRegistry.repoSubpath, isDirectory: true)
        try provider(in: gate, id: "acme.render", kind: "chart.render", generator: #"["./bin/r", "{source}", "{out}"]"#,
                     files: [("bin/r", "#!/bin/sh\n")], executable: ["bin/r"])
        try provider(in: user, id: "acme.future", kind: "chart.future", contract: 2)
        try provider(in: user, id: "acme.off", kind: "chart.off")
        try provider(in: user, id: "acme.comps", kind: "comp.screen", output: "canvas", entry: "screen.ndjson")
        let offers = host(disabled: ["user:acme.off"]).kinds(repo: repo)
        func why(_ kind: String) -> String? { offers.first { $0.kind == kind }?.unavailable }
        XCTAssertEqual(why("chart.render"), "acme.render runs a generator and needs approval in Settings → Flight Control → Providers")
        XCTAssertEqual(why("chart.off"), "acme.off is switched off in Settings → Flight Control")
        XCTAssertEqual(why("comp.screen"), ProviderHost.compsUnavailable)
        XCTAssertNil(why("diagram.sequence"))
        // A contract-2 provider is never partly loaded: it has no kinds to list, and is unusable.
        XCTAssertNil(offers.first { $0.kind == "chart.future" })
        // An agent that can't confine writes sees every kind as unavailable to it.
        let markdown = VisualKindCatalogue.markdown(offers, agent: .codex)
        XCTAssertTrue(markdown.contains("- `diagram.sequence` — this agent can't make visuals"), markdown)
        let claude = VisualKindCatalogue.markdown(offers, agent: .claude)
        XCTAssertTrue(claude.contains("- `chart.off` — acme.off is switched off"), claude)
    }

    /// A1-8: a repo provider that needs no approval can't take over a bundled kind id by
    /// declaring it under another provider id; the bundled kind stays.
    func testARepoProviderCantTakeABundledKindId() throws {
        let gate = repo.appendingPathComponent(ProviderRegistry.repoSubpath, isDirectory: true)
        try provider(in: gate, id: "a.anything", kind: "diagram.sequence", output: "html", entry: "index.html")
        let offers = host().kinds(repo: repo).filter { $0.kind == "diagram.sequence" }
        XCTAssertEqual(offers.map(\.providerID), ["fd.diagram.mermaid"])
    }

    /// A canvas kind with a comp maker is offered; its job's attempt calls the maker's attempt, and
    /// keeping it calls the maker's keep (R3-1).
    func testACanvasKindCallsTheInjectedCompMaker() async throws {
        try provider(in: user, id: "acme.comps", kind: "comp.screen", output: "canvas", entry: "screen.ndjson")
        struct Maker: CanvasCompMaking {
            func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
                throw CanvasCompError.failed("a human edit")
            }
            func makeAttempt(intake: UUID, attempt: CanvasCompAttempt, draft: URL) async throws -> CanvasCompResult {
                CanvasCompResult(states: ["root"], sizes: ["desktop"], entry: "export/root@desktop.html")
            }
            func keep(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async throws -> CanvasCompResult {
                CanvasCompResult(states: ["root"], sizes: ["desktop"], entry: "export/root@desktop.html")
            }
        }
        let host = host(canvas: Maker(), agentComps: true)
        let offer = try XCTUnwrap(host.kinds(repo: repo).first { $0.kind == "comp.screen" })
        XCTAssertNil(offer.unavailable)
        let attempt = CanvasCompAttempt(visualID: "v", base: "v-job-j-base", anchors: true, staging: "v-job-j-a1", author: "round")
        let outcome = await host.generate(offer, draft: tmp, intake: UUID(), visualID: VisualID(rawValue: "v")!, revision: 1, attempt: attempt)
        XCTAssertEqual(outcome, .comp(CanvasCompResult(states: ["root"], sizes: ["desktop"], entry: "export/root@desktop.html")))
        let kept = await host.keepComp(intake: UUID(), attempt: attempt, revision: 1, draft: tmp)
        XCTAssertEqual(kept, .comp(CanvasCompResult(states: ["root"], sizes: ["desktop"], entry: "export/root@desktop.html")))
        let none = await self.host().generate(offer, draft: tmp, intake: UUID(), visualID: VisualID(rawValue: "v")!, revision: 1, attempt: attempt)
        XCTAssertEqual(none, .failed(ProviderHost.compsUnavailable))
    }

    /// A canvas that holds the job's number for someone else is `taken`, never a failure: the job
    /// takes the next number (round 3, concern 2).
    func testACanvasThatHoldsTheNumberForSomeoneElseIsTaken() async throws {
        struct Maker: CanvasCompMaking {
            func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
                throw CanvasCompError.failed("a human edit")
            }
            func keep(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async throws -> CanvasCompResult {
                throw CanvasCompError.taken("v-r\(revision)")
            }
        }
        let attempt = CanvasCompAttempt(visualID: "v", base: "v-job-j-base", anchors: true, staging: "v-job-j-a1", author: "round")
        let outcome = await host(canvas: Maker(), agentComps: true).keepComp(intake: UUID(), attempt: attempt, revision: 2, draft: tmp)
        XCTAssertEqual(outcome, .taken)
    }

    /// The ruling on NEW-7: agents make no canvas comps until the canvas's atomic stream. Every canvas
    /// kind is unavailable with that reason, so the agents' catalogue, the round gates and the triage
    /// offer (all of which read `unavailable`) leave it out, and a job that asks anyway is refused
    /// before anything streams. Diagrams are unaffected; opening the gate offers comps again.
    func testAgentCompsWaitForTheAtomicStreamAndDiagramsDoNot() async throws {
        try provider(in: user, id: "acme.comps", kind: "comp.flow", output: "canvas", entry: "screen.ndjson")
        struct Maker: CanvasCompMaking {
            func makeComp(intake: UUID, visualID: String, revision: Int, draft: URL) async throws -> CanvasCompResult {
                CanvasCompResult(states: ["root"], sizes: ["desktop"], entry: "export/root@desktop.html")
            }
            func makeAttempt(intake: UUID, attempt: CanvasCompAttempt, draft: URL) async throws -> CanvasCompResult {
                CanvasCompResult(states: ["root"], sizes: ["desktop"], entry: "export/root@desktop.html")
            }
            func keep(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async throws -> CanvasCompResult {
                CanvasCompResult(states: ["root"], sizes: ["desktop"], entry: "export/root@desktop.html")
            }
        }
        XCTAssertFalse(AgentComps.available)
        let host = host(canvas: Maker())
        let offers = host.kinds(repo: repo)
        let comps = offers.filter { $0.output == "canvas" }
        XCTAssertTrue(comps.contains { $0.providerID == CanvasCompFiles.provider }, "the bundled comp kinds: \(comps.map(\.kind))")
        for comp in comps { XCTAssertEqual(comp.unavailable, AgentComps.reason, comp.kind) }
        for diagram in offers where diagram.output != "canvas" && diagram.providerID.hasPrefix("fd.diagram.") {
            XCTAssertNil(diagram.unavailable, diagram.kind)
        }
        XCTAssertNotNil(offers.first { $0.kind == "diagram.sequence" })
        let markdown = VisualKindCatalogue.markdown(offers, agent: .claude)
        XCTAssertTrue(markdown.contains(AgentComps.reason), markdown)
        let offer = try XCTUnwrap(comps.first)
        let attempt = CanvasCompAttempt(visualID: "v", base: "v-job-j-base", anchors: true, staging: "v-job-j-a1", author: "round")
        let made = await host.generate(offer, draft: tmp, intake: UUID(), visualID: VisualID(rawValue: "v")!, revision: 1, attempt: attempt)
        XCTAssertEqual(made, .failed(AgentComps.reason))
        let kept = await host.keepComp(intake: UUID(), attempt: attempt, revision: 1, draft: tmp)
        XCTAssertEqual(kept, .failed(AgentComps.reason))
        let open = self.host(canvas: Maker(), agentComps: true).kinds(repo: repo).filter { $0.output == "canvas" }
        XCTAssertTrue(open.allSatisfy { $0.unavailable == nil }, "\(open.map { ($0.kind, $0.unavailable) })")
    }

    // MARK: - Generating

    /// A user provider's generator runs in the sandbox on the agent's source and its output lands
    /// in the draft, where validation then reads it.
    func testAGeneratorRunsInTheSandboxAndWritesIntoTheDraft() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec"))
        try provider(in: user, id: "acme.render", kind: "chart.render", generator: #"["./bin/render", "{source}", "{out}"]"#,
                     entry: "chart.txt",
                     files: [("bin/render", "#!/bin/sh\nprintf '<svg xmlns=\"http://www.w3.org/2000/svg\"><text>%s</text></svg>' \"$(cat \"$1\")\" > \"$2/chart.svg\"\n")],
                     executable: ["bin/render"])
        let host = host()
        let offer = try XCTUnwrap(host.kinds(repo: repo).first { $0.kind == "chart.render" })
        XCTAssertTrue(offer.hasGenerator)
        let draft = tmp.appendingPathComponent("draft-1", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: draft.appendingPathComponent("chart.txt"))
        let outcome = await host.generate(offer, draft: draft, intake: UUID(), visualID: VisualID(rawValue: "v")!, revision: 1)
        XCTAssertEqual(outcome, .generated)
        let svg = try String(contentsOf: draft.appendingPathComponent("chart.svg"), encoding: .utf8)
        XCTAssertEqual(svg, #"<svg xmlns="http://www.w3.org/2000/svg"><text>hello</text></svg>"#)
    }

    /// A generator that fails is a reason the agent's retry can read.
    func testAFailingGeneratorIsAReason() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec"))
        try provider(in: user, id: "acme.render", kind: "chart.render", generator: #"["./bin/render"]"#,
                     files: [("bin/render", "#!/bin/sh\necho 'bad input on line 3' >&2\nexit 4\n")], executable: ["bin/render"])
        let host = host()
        let offer = try XCTUnwrap(host.kinds(repo: repo).first { $0.kind == "chart.render" })
        let draft = tmp.appendingPathComponent("draft-1", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        let outcome = await host.generate(offer, draft: draft, intake: UUID(), visualID: VisualID(rawValue: "v")!, revision: 1)
        XCTAssertEqual(outcome, .failed("the generator exited 4: bad input on line 3"))
    }

    // MARK: - The bundled folders

    /// `flightdeck provider check` passes on both bundled providers, exactly as an author's would.
    func testProviderCheckPassesOnTheBundledFolders() async throws {
        let root = try XCTUnwrap(ProviderHost.bundledRoot())
        for id in ["fd.diagram.mermaid", "fd.diagram.svg"] {
            let report = await ProviderCheck.run(folder: root.appendingPathComponent(id))
            XCTAssertEqual(report.exitCode, 0, report.text)
            XCTAssertTrue(report.text.contains("valid: \(id) 1.0.0"), report.text)
            XCTAssertFalse(report.text.contains("warning"), report.text)
        }
    }
}

/// `provider check --sample`: one visual per kind, made and validated as planning does, with a
/// scripted agent (no tokens).
final class ProviderSampleTests: XCTestCase {
    private final class Agent: ThreadTurnExecuting, @unchecked Sendable {
        let lock = NSLock()
        var requests: [ThreadTurnRequest] = []
        let write: @Sendable (URL, Int) -> Void
        init(write: @escaping @Sendable (URL, Int) -> Void) { self.write = write }
        func run(_ r: ThreadTurnRequest) async throws -> ThreadTurnOutcome {
            let n = lock.withLock { requests.append(r); return requests.count }
            if let draft = r.writable { write(draft, n) }
            return .answered(ThreadAnswer(reply: "ok"), sessionID: "s")
        }
    }

    func testEachKindIsMadeInADraftAndValidated() async throws {
        let root = try XCTUnwrap(ProviderHost.bundledRoot())
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderSample-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let agent = Agent { draft, _ in
            try? Data("flowchart TD\n  a --> b\n".utf8).write(to: draft.appendingPathComponent("diagram.mmd"))
            try? Data(#"{"title":"Sample"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
        }
        let made = await ProviderSample.run(folder: root.appendingPathComponent("fd.diagram.mermaid"), executor: agent,
                                            scratch: tmp)
        XCTAssertEqual(made.passed, 5, made.lines.joined(separator: "\n"))
        XCTAssertEqual(made.failed, 0)
        XCTAssertTrue(made.lines.contains("sample diagram.sequence: ok, made diagram.mmd, visual.json with haiku"), made.lines.joined(separator: "\n"))
        XCTAssertTrue(agent.requests.allSatisfy { $0.writable != nil && $0.agent == .claude && $0.model == "haiku" })
    }

    /// A1-13: the named folder is sampled even when a sibling has the same provider id, and a
    /// provider with kinds that samples none fails.
    func testTheNamedFolderIsSampledNotASibling() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderSample-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let parent = tmp.appendingPathComponent("providers", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let bundled = try XCTUnwrap(ProviderHost.bundledRoot()).appendingPathComponent("fd.diagram.svg")
        try FileManager.default.copyItem(at: bundled, to: parent.appendingPathComponent("z-target"))
        try FileManager.default.copyItem(at: bundled, to: parent.appendingPathComponent("a-sibling"))
        let agent = Agent { draft, _ in
            try? Data(#"<svg xmlns="http://www.w3.org/2000/svg"><rect width="1" height="1"/></svg>"#.utf8)
                .write(to: draft.appendingPathComponent("diagram.svg"))
            try? Data(#"{"title":"Sample"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
        }
        let made = await ProviderSample.run(folder: parent.appendingPathComponent("z-target"), executor: agent, scratch: tmp)
        XCTAssertEqual(made.passed, 1, made.lines.joined(separator: "\n"))
        XCTAssertTrue(agent.requests.first?.writable?.path.contains("fd-provider-sample") ?? false)
    }

    func testASampleThatKeepsFailingIsReportedAfterTwoRetries() async throws {
        let root = try XCTUnwrap(ProviderHost.bundledRoot())
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ProviderSample-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let agent = Agent { draft, _ in
            try? Data("<svg><image href=\"https://x.example/a.png\"/></svg>".utf8).write(to: draft.appendingPathComponent("diagram.svg"))
            try? Data(#"{"title":"Sample"}"#.utf8).write(to: draft.appendingPathComponent("visual.json"))
        }
        let made = await ProviderSample.run(folder: root.appendingPathComponent("fd.diagram.svg"), executor: agent, scratch: tmp)
        XCTAssertEqual(made.failed, 1)
        XCTAssertEqual(agent.requests.count, 3)
        XCTAssertEqual(made.lines, ["error: sample diagram.svg: diagram.svg reaches outside the visual: https://x.example/a.png "
                                    + "diagram.svg has an href to https://x.example/a.png; a picture runs nothing and links nowhere."])
    }
}
