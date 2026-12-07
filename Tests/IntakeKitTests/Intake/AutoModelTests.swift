import Foundation
import IntakeKit
import XCTest

/// Auto: a seat that runs its agent's top model, read from the CLI's own list when each round
/// starts, and the fall-back that moves a seat off a model the provider has retired. The lists
/// here are what each CLI printed on 2026-12-05.
final class AutoModelTests: XCTestCase {
    static let claude = [
        ModelOption(id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high", "xhigh", "max"]),
        ModelOption(id: "claude-fable-5-2", name: "Fable 5.2", efforts: ["low", "medium", "high", "xhigh", "max"]),
        ModelOption(id: "claude-haiku-4-5-20251001", name: "Haiku 4.5", efforts: []),
        ModelOption(id: "sonnet", name: "Sonnet 5.5 (latest)"),
        ModelOption(id: "opus", name: "Opus 5.5 (latest)"),
    ]
    static let codex = [
        ModelOption(id: "gpt-6.2-sol", name: "GPT 6.2 Sol", efforts: ["low", "medium", "high", "xhigh", "max"]),
        ModelOption(id: "gpt-6.2-astra", name: "GPT 6.2 Astra", efforts: ["low", "medium", "high", "xhigh", "max"]),
        ModelOption(id: "gpt-6-astra", name: "GPT 6 Astra", efforts: ["low", "medium", "high", "xhigh", "max"]),
    ]
    static let gemini = [
        ModelOption(id: "gemini-pro-orchestrator-neon", name: "Orchestrator (Neon)"),
        ModelOption(id: "gemini-4-neon-high", name: "Gemini 4 Neon (High)"),
        ModelOption(id: "gemini-4-carbon-high", name: "Gemini 4 Carbon (High)"),
    ]
    static let grok = [
        ModelOption(id: "grok-4.7-build-fast", name: "Grok 4.7 Build Fast"),
        ModelOption(id: "grok-4.7", name: "Grok 4.7"),
        ModelOption(id: "grok-4.6", name: "Grok 4.6"),
    ]

    // MARK: - The pick

    func testEachAgentPicksItsProvidersTopModel() {
        XCTAssertEqual(AutoModel.pick(agent: .claude, from: Self.claude)?.id, "claude-opus-5-5",
                       "the catalog's first model, not an alias")
        XCTAssertEqual(AutoModel.pick(agent: .codex, from: Self.codex)?.id, "gpt-6.2-sol")
        XCTAssertEqual(AutoModel.pick(agent: .gemini, from: Self.gemini)?.id, "gemini-4-neon-high",
                       "an Orchestrator entry is not a plain model")
        XCTAssertEqual(AutoModel.pick(agent: .grok, from: Self.grok)?.id, "grok-4.7",
                       "the highest version, its plain id before the fast variant grok lists first")
        XCTAssertNil(AutoModel.pick(agent: .opencode, from: [ModelOption(id: "ollama/qwen3", name: "Qwen3")]),
                     "opencode has no ranking")
    }

    func testClaudeWithOnlyAliasesListedPicksOpus() {
        let aliases = ["fable", "opus", "sonnet"].map { ModelOption(id: $0, name: $0) }
        XCTAssertEqual(AutoModel.pick(agent: .claude, from: aliases)?.id, "opus")
    }

    func testGrokRanksVersionsNumerically() {
        let list = ["grok-4.9", "grok-4.10", "grok-4.10-mini"].map { ModelOption(id: $0, name: $0) }
        XCTAssertEqual(AutoModel.pick(agent: .grok, from: list)?.id, "grok-4.10")
    }

    func testCodexCacheIsReadInCodexsPriorityOrder() throws {
        let data = Data("""
        {"models":[
         {"slug":"gpt-6-astra","display_name":"GPT-6-Astra","visibility":"list","priority":6},
         {"slug":"gpt-reserve","display_name":"Reserve","visibility":"hide","priority":2},
         {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","priority":1}
        ]}
        """.utf8)
        let options = try XCTUnwrap(ModelListSources.codexCache(data))
        XCTAssertEqual(options.map(\.id), ["gpt-6.2-sol", "gpt-6-astra"])
        XCTAssertEqual(AutoModel.pick(agent: .codex, from: options)?.id, "gpt-6.2-sol")
    }

    func testAgyIsReadInItsOwnOrder() {
        let listed = "gemini-4-neon-high\tGemini 4 Neon (High)\ngemini-4-carbon-high\tGemini 4 Carbon (High)\nclaude-opus-5-5-high\tClaude Opus 5.5 (High)\n"
        XCTAssertEqual(ModelListSources.agyList(listed).map(\.id), ["gemini-4-neon-high", "gemini-4-carbon-high"])
        XCTAssertEqual(GeminiProfile().parseModelList(listed), ["gemini-4-neon-high", "gemini-4-carbon-high"])
    }

    // MARK: - Resolving a seat

    func testAutoRunsTheTopModelAtTheSeatsEffort() {
        let (choice, note) = AutoModel.resolve(ModelChoice(agent: .codex, model: "auto", effort: "xhigh"), options: Self.codex)
        XCTAssertEqual(choice, ModelChoice(agent: .codex, model: "gpt-6.2-sol", effort: "xhigh"))
        XCTAssertNil(note)
    }

    func testAutoKeepsTheAccountOverride() {
        let account = AccountChoice.pool(PoolID("work"))
        let (choice, _) = AutoModel.resolve(ModelChoice(agent: .claude, model: "auto", effort: "high", account: account),
                                            options: Self.claude)
        XCTAssertEqual(choice.account, account)
        XCTAssertEqual(choice.model, "claude-opus-5-5")
    }

    func testAutoOnGeminiTakesNoEffort() {
        let (choice, _) = AutoModel.resolve(ModelChoice(agent: .gemini, model: "auto", effort: "high"), options: Self.gemini)
        XCTAssertEqual(choice, ModelChoice(agent: .gemini, model: "gemini-4-neon-high", effort: ""))
    }

    func testAutoWithNoListRunsTheProfilesDefaultAndSaysSo() {
        let (choice, note) = AutoModel.resolve(ModelChoice(agent: .gemini, model: "auto", effort: ""), options: [])
        XCTAssertEqual(choice.model, GeminiProfile.defaultPlanningModel)
        XCTAssertEqual(note, "No Gemini model list has been read yet, so Auto ran \(GeminiProfile.defaultPlanningModel).")
    }

    /// Polish 5 of intake 4DACB8D1: its gemini polisher named a model agy had retired, and the
    /// round halted. Now the seat runs Auto's pick and the round's note says why.
    func testARetiredModelRunsAutosPickInstead() {
        let (choice, note) = AutoModel.resolve(ModelChoice(agent: .gemini, model: "gemini-3.8-flash-high", effort: ""),
                                               options: Self.gemini)
        XCTAssertEqual(choice.model, "gemini-4-neon-high")
        XCTAssertEqual(note, "Gemini no longer offers gemini-3.8-flash-high, so Auto ran gemini-4-neon-high in its place.")
    }

    func testAListedFixedModelRunsAsNamed() {
        let fixed = ModelChoice(agent: .codex, model: "gpt-6-astra", effort: "high")
        XCTAssertEqual(AutoModel.resolve(fixed, options: Self.codex).choice, fixed)
    }

    func testAnUnlistedClaudeModelRunsAsNamed() {
        let fixed = ModelChoice(agent: .claude, model: "claude-opus-4-1", effort: "high")
        XCTAssertEqual(AutoModel.resolve(fixed, options: Self.claude).choice, fixed,
                       "claude takes full model names its catalog may not list")
    }

    func testAFixedModelWithNoListRunsAsNamed() {
        let fixed = ModelChoice(agent: .gemini, model: "gemini-3.8-flash-high", effort: "")
        XCTAssertEqual(AutoModel.resolve(fixed, options: []).choice, fixed, "no list proves nothing is retired")
    }

    // MARK: - Configs, menus and defaults

    func testMappingChoicesReachesEverySeat() {
        let auto = ModelChoice(agent: .codex, model: "auto", effort: "high")
        let config = RoundConfig(drafters: [Slot(auto, fallback: auto)], synthesizer: Slot(auto), reviewer: Slot(auto),
                                 integrator: auto, encoder: auto, polisher: auto, refinementCap: 1, polishCap: 1,
                                 freshEyesAndDedup: false, defaultPlay: .step, customized: false,
                                 crossReviewer: Slot(auto), reviewers: [Slot(auto, fallback: auto)], integrators: [auto],
                                 polishers: [auto, auto])
        var seen = 0
        let mapped = config.mappingChoices { choice in
            seen += 1
            return ModelChoice(agent: choice.agent, model: "gpt-6.2-sol", effort: choice.effort)
        }
        XCTAssertEqual(seen, 13, "every choice and fallback; the synthesizer's slot has none")
        XCTAssertFalse(String(decoding: (try? JSONEncoder().encode(mapped)) ?? Data(), as: UTF8.self).contains("\"auto\""))
    }

    func testAutoLeadsTheMenuNamedForWhatItRunsNow() {
        var available = AvailableModels(choices: [.gemini: ModelChoice(agent: .gemini, model: "auto", effort: ""),
                                                  .codex: ModelChoice(agent: .codex, model: "auto", effort: "high")])
        available.options = [.gemini: Self.gemini, .codex: Self.codex]
        XCTAssertEqual(available.menuOptions(for: .gemini).first, ModelOption(id: "auto", name: "Auto (Gemini 4 Neon (High))"))
        XCTAssertEqual(available.menuOptions(for: .gemini).count, Self.gemini.count + 1)
        XCTAssertEqual(available.modelLabel(agent: .codex, model: "auto"), "Codex > Auto (GPT 6.2 Sol)")
        XCTAssertEqual(available.effortValues(agent: .codex, model: "auto"), ["low", "medium", "high", "xhigh", "max"])
    }

    func testOpenCodeMenuHasNoAuto() {
        var available = AvailableModels(choices: [.opencode: ModelChoice(agent: .opencode, model: "", effort: "")])
        available.options = [.opencode: [ModelOption(id: "ollama/qwen3", name: "Qwen3")]]
        XCTAssertFalse(available.menuOptions(for: .opencode).contains { $0.id == "auto" })
    }

    func testNewSeatsStartOnAuto() {
        XCTAssertEqual(AvailableModels.defaults.codex, ModelChoice(agent: .codex, model: "auto", effort: "high"))
        XCTAssertEqual(AvailableModels.defaults.claude, ModelChoice(agent: .claude, model: "auto", effort: "high"))
        XCTAssertEqual(GrokProfile().autoPlanningChoice, ModelChoice(agent: .grok, model: "auto", effort: "medium"))
        XCTAssertEqual(OpenCodeProfile().autoPlanningChoice, OpenCodeProfile().defaultPlanningChoice)
    }

    // MARK: - The command line

    func testNoCommandLineEverCarriesAuto() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AutoModelTests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir); AutoModel.use(nil) }
        let store = ModelListStore.forIntakes(root: dir)
        store.save(Self.codex, agent: .codex, key: ModelListStore.defaultKey)
        let account = UUID()
        store.save([Self.codex[1]], agent: .codex, key: AccountChoice.account(account).key)
        AutoModel.use(store)

        func model(_ request: HeadlessRequest) throws -> String {
            let args = try HeadlessCommand.build(request, home: dir).arguments
            return args[try XCTUnwrap(args.firstIndex(of: "-m")) + 1]
        }
        let request = HeadlessRequest(agent: .codex, model: "auto", effort: "high", cwd: dir, readableDirs: [], prompt: "p",
                                      schemaFile: dir.appendingPathComponent("s.json"), schemaJSON: "{}", resumeSessionID: nil)
        XCTAssertEqual(try model(request), "gpt-6.2-sol", "the default list")
        var billed = request
        billed.account = AgentAccountRef(id: account.uuidString, home: dir)
        XCTAssertEqual(try model(billed), "gpt-6.2-astra", "the list of the account the seat bills")
    }
}
