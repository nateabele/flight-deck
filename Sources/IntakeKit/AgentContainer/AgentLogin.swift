import CryptoKit
import Darwin
import Foundation

/// A turn's login for its container (planning v2 wave 2, stream F): only its own CLI's, read
/// from where that CLI keeps it on the Mac, its refresh token removed (a leaked copy expires
/// with its access token), written into a private folder with a `manifest` naming where each file
/// goes in the agent's home. The image's `fd-agent-init` moves each file off that folder (so off
/// the Mac) into root-owned memory and links it into the home. The CLI reads it there; every
/// shell, `rg` and `git` it starts runs under a Landlock ruleset that cannot (`fd-landlock`).
/// The folder is removed when the turn ends.
public struct AgentLogin: Sendable {
    /// The keychain item's secret for a service name, or nil. Claude alone keeps its login there.
    let keychain: @Sendable (String) -> Data?
    let now: @Sendable () -> Date
    /// The CLI's home on the Mac when no variable names it.
    let userHome: String

    public init(keychain: @escaping @Sendable (String) -> Data?, now: @escaping @Sendable () -> Date = Date.init,
                userHome: String = AgentSandbox.accountHome.path) {
        self.keychain = keychain; self.now = now; self.userHome = userHome
    }

    public static let system = AgentLogin(keychain: AgentLogin.readKeychain)

    /// A login whose access token ends sooner than this is not staged: the turn runs in the
    /// sandbox, where the CLI can refresh it, and the next turn gets the fresh one.
    public static let minimumLife: TimeInterval = 30 * 60

    public struct Staged: Sendable, Equatable {
        /// The file's name in the staging folder.
        public var name: String
        /// Where it goes in the container (`/home/agent/…`).
        public var target: String

        public init(name: String, target: String) { self.name = name; self.target = target }
    }

    /// Claude's keychain item: "Claude Code-credentials", suffixed with the first 8 hex of
    /// sha256(CLAUDE_CONFIG_DIR) when that is set (measured against the keychain).
    public static func claudeService(configDirectory: String?) -> String {
        guard let configDirectory, !configDirectory.isEmpty else { return "Claude Code-credentials" }
        let digest = SHA256.hash(data: Data(configDirectory.utf8)).map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-" + digest.prefix(8)
    }

    /// Writes `agent`'s login into `folder` (made 0700) with its manifest. Nothing for a CLI
    /// that needs none (opencode's free models). Throws `loginUnavailable` when there is no
    /// login, it can't be read, or it is about to expire.
    public func stage(_ agent: AgentID, environment: [String: String], arguments: [String],
                      into folder: URL) throws(AgentContainerError) -> [Staged] {
        func home(_ key: String, _ fallback: String) -> String {
            environment[key].flatMap { $0.isEmpty ? nil : $0 } ?? (userHome + "/" + fallback)
        }
        let files: [(name: String, target: String, data: Data)]
        switch agent {
        case .claude:
            let service = Self.claudeService(configDirectory: environment[ClaudeProfile.homeEnvironmentKey])
            guard let item = keychain(service) else { throw .loginUnavailable(agent, "no keychain login (\(service))") }
            files = [(".credentials.json", AgentContainer.home + "/.claude/.credentials.json", try Self.withoutRefresh(agent, item, now: now()))]
        case .codex:
            let file = home(CodexProfile.homeEnvironmentKey, ".codex") + "/auth.json"
            files = [("auth.json", AgentContainer.home + "/.codex/auth.json", try Self.withoutRefresh(agent, try Self.read(agent, file), now: now()))]
        case .grok:
            let file = home(GrokProfile.homeEnvironmentKey, ".grok") + "/auth.json"
            files = [("auth.json", AgentContainer.home + "/.grok/auth.json", try Self.withoutRefresh(agent, try Self.read(agent, file), now: now()))]
        case .gemini:
            let file = userHome + "/.gemini/antigravity-cli/antigravity-oauth-token"
            files = [("antigravity-oauth-token", AgentContainer.home + "/.gemini/antigravity-cli/antigravity-oauth-token",
                      try Self.withoutRefresh(agent, try Self.read(agent, file), now: now()))]
        case .opencode:
            let file = home(OpenCodeProfile.homeEnvironmentKey, ".local/share") + "/opencode/auth.json"
            guard FileManager.default.fileExists(atPath: file) else { return [] }
            guard let only = try Self.openCodeProvider(try Self.read(agent, file), model: Self.model(arguments), now: now()) else { return [] }
            files = [("auth.json", AgentContainer.home + "/.local/share/opencode/auth.json", only)]
        }
        AgentSandbox.remove(folder)
        guard mkdir(folder.path, 0o700) == 0 else { throw .loginUnavailable(agent, "could not make the login folder: errno \(errno)") }
        var manifest = ""
        for file in files {
            let path = folder.appendingPathComponent(file.name).path
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw .loginUnavailable(agent, "could not write the login: errno \(errno)") }
            let wrote = file.data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            close(fd)
            guard wrote == file.data.count else { throw .loginUnavailable(agent, "could not write the login") }
            manifest += "\(file.name)\t\(file.target)\n"
        }
        do { try Data(manifest.utf8).write(to: folder.appendingPathComponent("manifest")) } catch {
            throw .loginUnavailable(agent, "could not write the login manifest")
        }
        return files.map { Staged(name: $0.name, target: $0.target) }
    }

    static func read(_ agent: AgentID, _ path: String) throws(AgentContainerError) -> Data {
        guard let data = FileManager.default.contents(atPath: path) else { throw .loginUnavailable(agent, "no login file at \(path)") }
        return data
    }

    /// The model argument (`-m`/`--model`), for opencode's provider.
    static func model(_ arguments: [String]) -> String? {
        zip(arguments, arguments.dropFirst()).first { $0.0 == "-m" || $0.0 == "--model" }?.1
    }

    /// `login` with its refresh token removed and its expiry checked. Never logs a value.
    public static func withoutRefresh(_ agent: AgentID, _ login: Data, now: Date) throws(AgentContainerError) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: login)) as? [String: Any] else {
            throw .loginUnavailable(agent, "its login isn't JSON")
        }
        let expiry: Date?
        switch agent {
        case .claude:
            guard var oauth = object["claudeAiOauth"] as? [String: Any], let access = oauth["accessToken"] as? String, !access.isEmpty else {
                throw .loginUnavailable(agent, "its login holds no access token")
            }
            oauth["refreshToken"] = nil
            oauth["refreshTokenExpiresAt"] = nil
            expiry = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            object["claudeAiOauth"] = oauth
        case .codex:
            guard var tokens = object["tokens"] as? [String: Any], let access = tokens["access_token"] as? String, !access.isEmpty else {
                if let key = object["OPENAI_API_KEY"] as? String, !key.isEmpty { expiry = nil; break }
                throw .loginUnavailable(agent, "its login holds no access token")
            }
            // Emptied, not removed: with no `refresh_token` field codex sends no bearer at all
            // ("401 Missing bearer", measured on 0.166).
            tokens["refresh_token"] = ""
            expiry = jwtExpiry(access)
            object["tokens"] = tokens
        case .grok:
            var soonest: Date?
            for (key, value) in object {
                guard var entry = value as? [String: Any] else { continue }
                entry["refresh_token"] = nil
                if let text = entry["expires_at"] as? String, let date = isoDate(text) { soonest = min(soonest ?? date, date) }
                object[key] = entry
            }
            guard !object.isEmpty else { throw .loginUnavailable(agent, "its login is empty") }
            expiry = soonest
        case .gemini:
            guard var token = object["token"] as? [String: Any], let access = token["access_token"] as? String, !access.isEmpty else {
                throw .loginUnavailable(agent, "its login holds no access token")
            }
            token["refresh_token"] = nil
            expiry = (token["expiry"] as? String).flatMap(isoDate)
            object["token"] = token
        case .opencode:
            expiry = nil
        }
        if let expiry, expiry.timeIntervalSince(now) < minimumLife {
            throw .loginUnavailable(agent, "its access token expires in under \(Int(minimumLife / 60)) minutes")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            throw .loginUnavailable(agent, "its login could not be rewritten")
        }
        return data
    }

    /// opencode's `auth.json` narrowed to the model's provider (`provider/model`), an OAuth
    /// entry's refresh token removed; nil when that provider needs no login.
    static func openCodeProvider(_ login: Data, model: String?, now: Date) throws(AgentContainerError) -> Data? {
        guard let object = (try? JSONSerialization.jsonObject(with: login)) as? [String: Any] else {
            throw .loginUnavailable(.opencode, "its login isn't JSON")
        }
        guard let provider = model?.split(separator: "/").first.map(String.init), var entry = object[provider] as? [String: Any] else {
            return nil
        }
        entry["refresh"] = nil
        if let expires = entry["expires"] as? NSNumber, Date(timeIntervalSince1970: expires.doubleValue / 1000).timeIntervalSince(now) < minimumLife {
            throw .loginUnavailable(.opencode, "its \(provider) access token expires in under \(Int(minimumLife / 60)) minutes")
        }
        return try? JSONSerialization.data(withJSONObject: [provider: entry], options: [.sortedKeys])
    }

    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let exp = claims["exp"] as? NSNumber else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        // Go's RFC 3339 with nanoseconds (agy): drop the fraction.
        let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return formatter.date(from: trimmed)
    }

    /// `security find-generic-password -s <service> -w`, stdin closed, ten seconds at most.
    /// The secret goes from its pipe into memory, never to a log.
    @Sendable static func readKeychain(_ service: String) -> Data? {
        guard let out = AgentContainerRuntime.bounded("/usr/bin/security", ["find-generic-password", "-s", service, "-w"],
                                                      environment: nil, timeout: 10), out.status == 0 else { return nil }
        let text = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : Data(text.utf8)
    }
}
