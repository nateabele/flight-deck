import Foundation
import IntakeKit

/// Which models answer the control tower, chosen in Settings → Devices → Voice.
///
/// Stored as one optional field of `Preferences`, so an older blob without it still decodes and
/// "never configured" stays distinct from "chose the defaults".
struct TowerSettings: Codable, Equatable {
    enum Provider: String, Codable { case claude, local }

    struct Choice: Codable, Equatable {
        var provider: Provider
        var model: String
        var effort: String?
        /// The address of a local OpenAI-compatible server; only read when `provider == .local`.
        var localURL: String?
    }

    var primary: Choice
    /// Takes over on an error or after six seconds. Nil: the main model is the only one.
    var secondary: Choice?

    static let standard = TowerSettings(
        primary: Choice(provider: .claude, model: "claude-haiku-5-5", effort: nil, localURL: nil),
        secondary: Choice(provider: .claude, model: "claude-sonnet-5-5", effort: "low", localURL: nil))

    /// The effort that will actually be sent: the chosen one only if the model takes it. Claude
    /// rejects an effort flag on a model without one (Haiku), and a stale value left behind by
    /// switching models must not turn into a failed request.
    static func effort(_ chosen: String?, model: String, available: AvailableModels?) -> String? {
        guard let chosen, !chosen.isEmpty else { return nil }
        let levels = (available ?? AvailableModels(codex: nil, claude: nil))
            .effortValues(agent: .claude, model: model)
        return levels.contains(chosen) ? chosen : nil
    }

    /// The short reason Settings' Test button shows. Every error is content-free by design
    /// (`TowerModelError`), so each kind is named for what it is; calling them all "address not
    /// allowed" sent a person with a stopped local server off to fix an address that was fine.
    static func testFailure(_ error: Error) -> String {
        switch error {
        case TowerModelError.failed(let why): return why
        case TowerModelError.timedOut: return "no answer in time"
        case TowerModelError.unavailable: return "no answer"
        case is AgentContainerError: return "address not allowed"
        case let url as URLError:
            switch url.code {
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost: return "nothing answered at that address"
            case .timedOut: return "no answer in time"
            default: return "connection failed (\(url.code.rawValue))"
            }
        default: return "failed"
        }
    }

    /// The choice after picking `provider` for one slot (nil: None). The provider it already has
    /// changes nothing, so re-picking never drops a chosen model or effort; a new provider starts
    /// from that slot's own default, so a backup set to Claude is the standard backup (Sonnet),
    /// not a second Haiku behind the first.
    static func switching(_ current: Choice?, to provider: Provider?, backup: Bool) -> Choice? {
        guard let provider else { return nil }
        if let current, current.provider == provider { return current }
        switch provider {
        case .claude: return backup ? standard.secondary : standard.primary
        case .local: return Choice(provider: .local, model: "", effort: nil, localURL: "http://127.0.0.1:11434/v1")
        }
    }

    /// The effort the picker shows: the stored one if this model takes it, else Default (""),
    /// which is also what `effort(_:model:available:)` sends. A stored value the list lacks
    /// would leave the picker with nothing selected.
    static func shownEffort(_ chosen: String?, among efforts: [String]) -> String {
        guard let chosen, efforts.contains(chosen) else { return "" }
        return chosen
    }

    /// Builds the main model with the second behind it. Throws when a local address is not
    /// localhost; the service then answers `model_unavailable` and acts on nothing.
    func makeModel(runner: HeadlessRunner, available: AvailableModels? = nil,
                   clock: any Clock<Duration> = ContinuousClock()) throws -> TowerModel {
        let first = try primary.build(runner: runner, available: available)
        let second = try secondary?.build(runner: runner, available: available)
        return FallbackTowerModel(primary: first, secondary: second, clock: clock)
    }

    /// A model per request that reads Settings each time, so a change applies to the next one.
    /// A bad setting yields a model that fails every call, not a quiet fall back to the defaults:
    /// the person chose something, and "I can't reach the tower model" tells them to look.
    @MainActor
    static func modelFactory(preferences: PreferencesStore, runner: HeadlessRunner,
                             available: @escaping @MainActor () -> AvailableModels? = { nil }) -> @MainActor () -> TowerModel {
        return {
            let settings = preferences.tower
            return (try? settings.makeModel(runner: runner, available: available())) ?? UnavailableTowerModel()
        }
    }
}

extension TowerSettings.Choice {
    func build(runner: HeadlessRunner, available: AvailableModels?) throws -> TowerModel {
        switch provider {
        case .claude:
            return ClaudeTowerModel(model: model, effort: TowerSettings.effort(effort, model: model, available: available), runner: runner)
        case .local:
            let endpoint = try AgentLocalUpstream.parse(localURL ?? "")
            return LocalTowerModel(endpoint: endpoint, model: model)
        }
    }
}

/// Stands in for a model that could not be built, so the service replies `model_unavailable`.
struct UnavailableTowerModel: TowerModel {
    func complete(system: String, user: String, schema: String) async throws -> Data {
        throw TowerModelError.unavailable
    }
}
