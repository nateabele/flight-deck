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
