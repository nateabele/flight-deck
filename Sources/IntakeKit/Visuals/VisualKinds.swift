import Foundation

/// One kind a visual provider offers, as ThreadRunner, rounds and triage see it (spec §9). Built
/// by `ProviderHost` (ProviderKit, which IntakeKit cannot import) from `ProviderRegistry`; plain
/// values here so the catalogue, the validator and the job runner are pure and testable.
public struct VisualKindOffer: Codable, Equatable, Sendable {
    public var kind: String
    public var providerID: String
    public var providerVersion: String
    public var providerName: String
    public var summary: String
    /// `html | svg | png | mermaid | canvas`.
    public var output: String
    /// The file the agent writes, relative to the draft.
    public var entry: String
    public var states: [String]
    public var sizes: [String]
    /// `nodes | canvas | dom | xy`, nil when the kind takes no pins.
    public var pins: String?
    public var costSeconds: Int?
    public var costTokens: Int?
    /// The kind's instructions, an absolute path the agent reads.
    public var instructions: String?
    /// The provider folder, for copying `assets`.
    public var providerFolder: String?
    public var assets: [String]
    /// The provider declares a `[generator]` that runs after the agent writes.
    public var hasGenerator: Bool
    /// Why the kind can't be made here: repo trust, a newer contract, switched off. nil means
    /// available. The agent's own limits ("this agent can't make visuals") are added per turn.
    public var unavailable: String?

    public init(kind: String, providerID: String, providerVersion: String = "1.0.0", providerName: String = "",
                summary: String, output: String, entry: String, states: [String] = [], sizes: [String] = ["default"],
                pins: String? = nil, costSeconds: Int? = nil, costTokens: Int? = nil, instructions: String? = nil,
                providerFolder: String? = nil, assets: [String] = [], hasGenerator: Bool = false, unavailable: String? = nil) {
        self.kind = kind; self.providerID = providerID; self.providerVersion = providerVersion
        self.providerName = providerName; self.summary = summary; self.output = output; self.entry = entry
        self.states = states; self.sizes = sizes; self.pins = pins; self.costSeconds = costSeconds
        self.costTokens = costTokens; self.instructions = instructions; self.providerFolder = providerFolder
        self.assets = assets; self.hasGenerator = hasGenerator; self.unavailable = unavailable
    }

    /// The kind's instructions text, read without following a link (A1-11): it is inlined into
    /// the agent's prompt, which goes to the model's vendor. nil when the file is not a plain
    /// file inside the provider folder.
    public func readInstructions() -> String? {
        guard let path = instructions, let folder = providerFolder else { return nil }
        let root = URL(fileURLWithPath: folder).standardizedFileURL.path
        let file = URL(fileURLWithPath: path).standardizedFileURL.path
        guard file.hasPrefix(root + "/"), let parts = VisualDraft.safeComponents(String(file.dropFirst(root.count + 1))),
              let data = ConfinedFile.read(root: root, parts: parts, limit: 1 << 20) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public var cost: StructuredQuestion.Cost? {
        guard costSeconds != nil || costTokens != nil else { return nil }
        return StructuredQuestion.Cost(seconds: costSeconds ?? 0, tokens: costTokens ?? 0)
    }

    /// How the manifest names its pin scheme (§7): node ids for diagrams, element ids for comps
    /// and pages, a position otherwise.
    public var pinScheme: PinScheme {
        switch pins {
        case "nodes": .node
        case "canvas", "dom": .element
        default: .position
        }
    }
}

/// What making a revision's files past the agent's own writing came to: a generator ran, or the
/// canvas made a comp (which names its own states, sizes and entry page).
public enum VisualGenerateOutcome: Equatable, Sendable {
    case nothingToRun
    case generated
    case comp(CanvasCompResult)
    case failed(String)
    /// The canvas holds `<visual>-r<n>` for someone else already: the job takes the next number.
    case taken
}

/// The provider side of making a visual, injected into ThreadRunner by the `flightdeck` process
/// (ProviderKit's `ProviderHost`), which links the registry, the sandbox and the canvas.
public protocol VisualProviderHosting: Sendable {
    /// Every kind of every enabled provider visible from `repo`, and the kinds that can't be used
    /// here, each with its reason.
    func kinds(repo: URL?) -> [VisualKindOffer]
    /// Runs what the kind declares after the agent has written `draft`: its `[generator]` in the
    /// sandbox, or for `output = "canvas"` the canvas comp maker's attempt (`attempt`, which a comp
    /// needs). `.nothingToRun` for a data-only kind.
    func generate(_ offer: VisualKindOffer, draft: URL, intake: UUID, visualID: VisualID, revision: Int,
                  attempt: CanvasCompAttempt?) async -> VisualGenerateOutcome
    /// A comp's validated attempt kept as revision `revision` (R3-1): `.comp` with the export made from
    /// `<visual>-r<n>`, `.taken` when another writer holds the number.
    func keepComp(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async -> VisualGenerateOutcome
}

extension VisualProviderHosting {
    /// A kind that is not a comp.
    public func generate(_ offer: VisualKindOffer, draft: URL, intake: UUID, visualID: VisualID, revision: Int) async
        -> VisualGenerateOutcome {
        await generate(offer, draft: draft, intake: intake, visualID: visualID, revision: revision, attempt: nil)
    }
    public func keepComp(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async -> VisualGenerateOutcome {
        .failed("comps aren't available here")
    }
}

/// The catalogue as an agent reads it: `visuals.md` in a thread's workspace and a round's
/// prompt. Kinds the agent can make, then the ones it can't with the reason, then the plan's
/// visuals with their files.
public enum VisualKindCatalogue {
    /// What the agent says when its adapter can't confine writes to the draft folder (§5, R1).
    public static let agentCannotMakeVisuals = "this agent can't make visuals"

    /// The reason `offer` can't be made by `agent`, or nil when it can.
    public static func unavailable(_ offer: VisualKindOffer, agent: AgentID?) -> String? {
        if let reason = offer.unavailable { return reason }
        if let agent, !HeadlessCommand.threadConfinesWrites(agent) { return agentCannotMakeVisuals }
        return nil
    }

    public static func markdown(_ offers: [VisualKindOffer], agent: AgentID?, visuals: [VisualCatalogueEntry] = []) -> String {
        var s = "# Visuals\n\n"
        let usable = offers.filter { unavailable($0, agent: agent) == nil }
        let unusable = offers.filter { unavailable($0, agent: agent) != nil }
        if usable.isEmpty {
            s += "No visual kinds can be made here.\n"
        } else {
            s += "Kinds you can make (`makeVisual` with `visualKind`, or `addAlternate`):\n\n"
            for o in usable {
                var line = "- `\(o.kind)` — \(o.summary) (\(o.providerID), writes `\(o.entry)`"
                if let c = o.cost { line += ", about \(c.seconds) s and \(c.tokens) tokens" }
                line += ")"
                if let i = o.instructions { line += "\n  Instructions: \(i)" }
                s += line + "\n"
            }
        }
        if !unusable.isEmpty {
            s += "\nKinds you can't make here:\n\n"
            for o in unusable { s += "- `\(o.kind)` — \(unavailable(o, agent: agent) ?? "")\n" }
        }
        if !visuals.isEmpty {
            s += "\nVisuals already in the plan:\n\n"
            for v in visuals {
                s += "- `\(v.id)` (\(v.kind), r\(v.primaryRevision)) \(v.title)"
                if let section = v.section { s += " under “\(section)”" }
                s += "\n  Source: \(v.sourcePath)"
                if let snap = v.snapshotPath { s += "\n  Snapshot: \(snap)" }
                s += "\n"
            }
        }
        return s
    }
}
