import Foundation

/// The one setting from the operator's `~/.codex/config.toml` every headless codex run carries
/// back: `service_tier`. `HeadlessCommand.codexIsolation`'s `--ignore-user-config` drops the
/// file wholesale — its MCP servers and hooks, which is the point, but also `service_tier`,
/// which on this machine is `"fast"`. Without it every round seat silently ran on the default
/// tier, slower than the user's own codex. Nothing else is carried: the file also starts MCP
/// servers that write outside the sandbox, so this stays an allow-list of exactly one key.
/// (`leavesWorkspaceWrite` only asks about the file, for a tab, and carries nothing.)
public enum CodexUserConfig {
    /// `service_tier`'s value, or nil for a missing/unreadable file, no such key, or a value
    /// that isn't a plain identifier. A minimal line parse rather than a TOML parser: only a
    /// top-level `service_tier = "…"` (before the first `[table]` header) counts, since the
    /// same key under a table is some other setting's. The identifier check is what makes it
    /// safe to splice into `-c service_tier="<value>"` — a quote or newline can't escape it.
    public static func serviceTier(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        serviceTier(configDirectory: home.appendingPathComponent(".codex", isDirectory: true))
    }

    /// The same read from a config directory directly — what `CODEX_HOME` names. A seat bound
    /// to a non-default account carries THAT account's tier, since `--ignore-user-config`
    /// dropped that account's file, not the built-in one (`CodexProfile.serviceTierArguments`).
    public static func serviceTier(configDirectory: URL) -> String? {
        guard let value = topLevel("service_tier", configDirectory: configDirectory),
              value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote else { return nil }
        let inner = value.dropFirst().dropLast()
        guard !inner.isEmpty, inner.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        return String(inner)
    }

    /// Whether the config leaves the sandbox at workspace-write, or does not say. A value this cannot
    /// read counts as another choice, and so does a `profile`, which may choose a sandbox in its own
    /// table: what asks is about to make a folder writable.
    public static func leavesWorkspaceWrite(configDirectory: URL) -> Bool {
        func isUnset(_ key: String, or allowed: String) -> Bool {
            guard let value = topLevel(key, configDirectory: configDirectory) else { return true }
            return value == "\"\(allowed)\"" || value == "'\(allowed)'"
        }
        return topLevel("profile", configDirectory: configDirectory) == nil
            && isUnset("sandbox_mode", or: "workspace-write") && isUnset("default_permissions", or: ":workspace")
    }

    /// The value of a top-level key as it is written, quotes included and without a comment.
    private static func topLevel(_ key: String, configDirectory: URL) -> String? {
        let file = configDirectory.appendingPathComponent("config.toml")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { return nil }
            guard line.hasPrefix(key) else { continue }
            let rest = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("=") else { continue }
            var value = rest.dropFirst().trimmingCharacters(in: .whitespaces)
            if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]).trimmingCharacters(in: .whitespaces) }
            return value
        }
        return nil
    }

    /// `-c service_tier="<value>"` when the config in `configDirectory` sets one, else nothing.
    static func arguments(configDirectory: URL) -> [String] {
        serviceTier(configDirectory: configDirectory).map { ["-c", "service_tier=\"\($0)\""] } ?? []
    }
}
