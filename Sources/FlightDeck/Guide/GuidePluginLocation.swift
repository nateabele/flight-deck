import Foundation

/// Where the guide pack lives: a second Claude-plugin-shaped folder, kept apart from
/// `ClaudePlugin` so its skills load only into guided tabs, and so `ClaudePlugin`'s skill
/// folders still match the launch set `CodexBundledSkillTests` checks.
enum GuidePluginLocation {
    /// The bundle's pack, or nil when the bundle does not carry one. `bundle` is a parameter for
    /// the same reason as `ClaudePluginLocation.directory`: under `xctest` the main bundle is not the app.
    static func directory(bundle: Bundle) -> URL? {
        guard let url = bundle.url(forResource: "GuidePlugin", withExtension: nil),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("hooks/hooks.json").path)
        else { return nil }
        return url
    }

    /// A skill's text inside `pack`, for an agent that must read it because it does not list it.
    static func skillFile(_ name: String, in pack: URL) -> URL {
        pack.appendingPathComponent("skills/\(name)/SKILL.md")
    }

    /// The pack to name in a file that outlives this run, without writing one: the owned copy where a
    /// guided tab has already put it, because its path survives an app update.
    static func readable(bundle: Bundle) -> URL? {
        FileManager.default.fileExists(atPath: skillFile("guide-start", in: materializedDirectory).path)
            ? materializedDirectory : directory(bundle: bundle)
    }

    /// The script that runs a guide hook in an agent whose hooks are files in its home. The owned
    /// copy first, as `AgentOrientation.promptHookScript` does and for the same reason: its path
    /// outlives an app update.
    static func hookScript(bundle: Bundle) -> URL? {
        [materializedDirectory, directory(bundle: bundle)]
            .compactMap { $0?.appendingPathComponent("bin/fd-guide-hook") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Where claude runs the pack from. Claude writes type declarations into any `--plugin-dir`
    /// it loads, and a write into the signed bundle would break its signature (see
    /// `ClaudePluginLocation.materializedDirectory`).
    static var materializedDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Flight Deck", isDirectory: true)
            .appendingPathComponent("guide-plugin-\(ClaudePluginLocation.buildTag)", isDirectory: true)
    }

    /// Brings an owned copy that is already there up to date at app startup, and says whether the
    /// pack changed since the last run. A guided claude tab adopted from that run still has the old
    /// pack loaded, and `SessionStore.armPluginReload` has it reload the copy refreshed here.
    ///
    /// With no copy no tab was ever guided, so none is made and nothing is reported. The fingerprint
    /// is recorded all the same, or the run after the first guided tab would look like a change. After
    /// a failed copy it is not, so the next launch tries again.
    static func refreshAtStartup(source: URL?, destination: URL = materializedDirectory, defaults: UserDefaults) -> Bool {
        guard let source else { return false }
        let hasCopy = FileManager.default.fileExists(atPath: destination.path)
        if hasCopy, !ClaudePluginLocation.refreshMaterialized(from: source, to: destination) { return false }
        let changed = PluginReload.pluginChanged(
            current: PluginReload.fingerprint(of: source), defaults: defaults, key: PluginReload.guidePackDefaultsKey())
        return hasCopy && changed
    }

    /// The owned copy, brought up to date. A failed copy falls back to the bundle: a broken
    /// signature is recoverable, a guided tab with no gate hooks is not.
    static func current(bundle: Bundle) -> URL? {
        guard let source = directory(bundle: bundle) else { return nil }
        do {
            return try ClaudePluginLocation.materialize(from: source, to: materializedDirectory)
        } catch {
            NSLog("[GuidePluginLocation] failed to materialize \(source.path) to \(materializedDirectory.path): \(error), falling back to signed bundle")
            return source
        }
    }
}
