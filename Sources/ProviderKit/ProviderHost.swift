import Foundation
import HostKit
import IntakeKit

/// The provider side of making a visual (spec §9, wave 2), as ThreadRunner calls it through
/// `VisualProviderHosting`. It lives here, not in IntakeKit, because it needs the registry, the
/// trust store and the sandbox, which IntakeKit cannot import; the `flightdeck` process links it
/// and hands it to ThreadRunner.
///
/// - **The catalogue** is every enabled provider's kinds, and every kind that can't be used here
///   with the reason: repo trust ("needs approval"), the contract ("needs a newer Flight Deck"),
///   the person's switch in Settings, or comps when this build has no canvas.
/// - **Generating** runs a declared `[generator]` through `ProviderSandbox` (sandboxed, no
///   network, a timeout, output copied back into the draft only), or for `output = "canvas"` the
///   injected `CanvasCompMaking`. With no comp maker, a canvas kind is unavailable, and a job that
///   reaches one anyway fails with "comps aren't available yet".
///
/// Validation and the manifest are IntakeKit's (`VisualDraftValidator`, `VisualRevisionWriter`),
/// so the logic tests check them and `provider check --sample` validates exactly as planning does.
public final class ProviderHost: VisualProviderHosting, @unchecked Sendable {
    public static let compsUnavailable = "comps aren't available yet"

    public let registry: ProviderRegistry
    private let disabled: @Sendable () -> Set<String>
    private let sandbox: ProviderSandbox
    private let canvas: (any CanvasCompMaking)?
    /// `AgentComps.available`; a test opens it to reach the agent-comp path behind it.
    private let agentComps: Bool
    private let lock = NSLock()
    /// The provider each offered kind came from, by folder: `generate` runs exactly the provider
    /// the catalogue offered, with the trust it was resolved with.
    private var resolved: [String: ResolvedProvider] = [:]

    public init(registry: ProviderRegistry, disabled: @escaping @Sendable () -> Set<String> = ProviderHost.savedDisabled,
                sandbox: ProviderSandbox = ProviderSandbox(), canvas: (any CanvasCompMaking)? = nil,
                agentComps: Bool = AgentComps.available) {
        self.registry = registry
        self.disabled = disabled
        self.sandbox = sandbox
        self.canvas = canvas
        self.agentComps = agentComps
    }

    /// The registry the app and the `flightdeck` process use: the person's providers folder and the
    /// bundled ones (`Contents/Resources/VisualProviders`, which `Bundle.main` finds from the CLI
    /// in `Contents/MacOS` as well as from the app).
    public static func live(canvas: (any CanvasCompMaking)? = nil) -> ProviderHost {
        let support = ProviderTrustStore.defaultDirectory
        return ProviderHost(registry: ProviderRegistry(userRoot: support.appendingPathComponent("visual-providers", isDirectory: true),
                                                       bundledRoot: bundledRoot(), trustStore: ProviderTrustStore()),
                            canvas: canvas)
    }

    /// `Resources/VisualProviders` in whichever loaded bundle has it, the way `MermaidLibrary`
    /// finds `Resources/Visuals`: under `xctest` the app is not `Bundle.main`.
    public static func bundledRoot() -> URL? {
        for bundle in [Bundle.main] + Bundle.allBundles {
            if let url = bundle.url(forResource: "VisualProviders", withExtension: nil),
               FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// The off switches Settings → Flight Control keeps (`ProvidersSettingsModel.disabledKey`), read
    /// from the app's own defaults so the CLI sees the same switches.
    public static let savedDisabled: @Sendable () -> Set<String> = {
        let defaults = UserDefaults(suiteName: "dev.flightdeck.FlightDeck") ?? .standard
        return Set(defaults.stringArray(forKey: "visualProviders.disabled.v2") ?? [])
    }

    // MARK: - The catalogue

    public func kinds(repo: URL?) -> [VisualKindOffer] {
        let off = disabled()
        let resolvedProviders = registry.resolve(repo: repo)
        let winners = Set(resolvedProviders.filter { $0.trust != .unusable }.map(\.id))
        // Bundled and user providers first (A1-8): a kind id is the human's word for what they
        // approved, so a repo provider of another id can't take one over. A repo provider of
        // the SAME id still overrides, by the registry's own precedence.
        let providers = resolvedProviders.filter { $0.source != .repo } + resolvedProviders.filter { $0.source == .repo }
        var out: [VisualKindOffer] = []
        var seen = Set<String>()
        for provider in providers {
            // A broken copy of a provider another source supplies is not offered twice.
            if provider.trust == .unusable, winners.contains(provider.id) { continue }
            for offer in offers(for: provider, disabled: off) where seen.insert(offer.kind).inserted { out.append(offer) }
        }
        return out
    }

    /// One provider's kinds, each with the reason it can't be used, if any. A usable provider is
    /// remembered, so `generate` runs exactly the provider this offered.
    func offers(for provider: ResolvedProvider, disabled off: Set<String> = []) -> [VisualKindOffer] {
        guard let manifest = provider.manifest else { return [] }
        let reason = unavailable(provider, disabled: off)
        if reason == nil { lock.withLock { resolved[provider.folder.standardizedFileURL.path] = provider } }
        return manifest.kinds.map { kind in
            var why = reason
            if why == nil, kind.output == .canvas, canvas == nil { why = Self.compsUnavailable }
            // Agents make no canvas comps until the canvas's atomic stream (NEW-7 ruling).
            if why == nil, kind.output == .canvas, !agentComps { why = AgentComps.reason }
            return VisualKindOffer(
                kind: kind.id, providerID: manifest.id, providerVersion: manifest.version, providerName: manifest.name,
                summary: kind.summary, output: kind.output.rawValue, entry: kind.entry, states: kind.states,
                sizes: kind.sizes, pins: kind.pins?.rawValue, costSeconds: kind.cost?.seconds, costTokens: kind.cost?.tokens,
                instructions: provider.folder.appendingPathComponent(kind.instructions).path,
                providerFolder: provider.folder.path, assets: kind.assets, hasGenerator: manifest.generator != nil,
                unavailable: why)
        }
    }

    private func unavailable(_ p: ResolvedProvider, disabled: Set<String>) -> String? {
        switch p.trust {
        case .repoNeedsApproval:
            return "\(p.id) runs a generator and needs approval in Settings → Flight Control → Providers"
        case .unusable:
            if p.needsNewerFlightDeck { return "\(p.id) needs a newer Flight Deck" }
            return "\(p.id) is broken: \(p.problems.first(where: { $0.severity == .error })?.message ?? "it could not be read")"
        case .bundled, .user, .repoDataOnly, .repoApproved:
            if disabled.contains(ProviderRegistry.disabledEntry(p)) { return "\(p.id) is switched off in Settings → Flight Control" }
            if p.manifest?.generator?.network == true { return "\(p.id)'s generator asks for the network, which providers may not have" }
            return nil
        }
    }

    // MARK: - Generating

    public func keepComp(intake: UUID, attempt: CanvasCompAttempt, revision: Int, draft: URL) async -> VisualGenerateOutcome {
        guard let canvas else { return .failed(Self.compsUnavailable) }
        guard agentComps else { return .failed(AgentComps.reason) }
        return await Self.comp { try await canvas.keep(intake: intake, attempt: attempt, revision: revision, draft: draft) }
    }

    /// A canvas call's outcome, in the job's words.
    static func comp(_ call: () async throws -> CanvasCompResult) async -> VisualGenerateOutcome {
        do { return .comp(try await call()) }
        catch CanvasCompError.appNotRunning { return .failed("open Flight Deck to make comps") }
        catch CanvasCompError.canvasDisabled { return .failed(Self.compsUnavailable) }
        catch CanvasCompError.taken { return .taken }
        catch CanvasCompError.failed(let why) { return .failed("the canvas couldn't make the comp: \(why)") }
        catch { return .failed("the canvas couldn't make the comp: \(error)") }
    }

    public func generate(_ offer: VisualKindOffer, draft: URL, intake: UUID, visualID: VisualID, revision: Int,
                         attempt: CanvasCompAttempt?) async -> VisualGenerateOutcome {
        if offer.output == ProviderKind.Output.canvas.rawValue {
            guard let canvas else { return .failed(Self.compsUnavailable) }
            guard agentComps else { return .failed(AgentComps.reason) }
            guard let attempt else { return .failed("a comp is made by an attempt, which this job did not name") }
            return await Self.comp { try await canvas.makeAttempt(intake: intake, attempt: attempt, draft: draft) }
        }
        guard offer.hasGenerator else { return .nothingToRun }
        guard let folder = offer.providerFolder,
              let provider = lock.withLock({ resolved[URL(fileURLWithPath: folder).standardizedFileURL.path] }) else {
            return .failed("the provider \(offer.providerID) is no longer available")
        }
        // `{source}` is the agent's entry file and `{draft}` its folder, both read-only to the
        // generator; `{out}` is the sandbox's private output folder, delivered into the draft.
        let source = draft.appendingPathComponent(offer.entry)
        do {
            let outcome = try await sandbox.run(provider, outputDirectory: draft, inputDirectory: draft,
                                                placeholders: ["source": Self.realPath(source), "draft": Self.realPath(draft),
                                                               "kind": offer.kind])
            switch outcome {
            case .exited(0, _, _, _): return .generated
            case .exited(let code, _, let stderr, _):
                let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failed("the generator exited \(code)" + (detail.isEmpty ? "" : ": \(String(detail.suffix(400)))"))
            case .timedOut: return .failed("the generator did not finish in time")
            case .outputTooLarge(let what): return .failed("the generator's \(what) is over the size limit")
            }
        } catch {
            return .failed("the generator could not run: \(error)")
        }
    }

    private static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
