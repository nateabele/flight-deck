import CryptoKit
import Darwin
import Foundation

/// A turn's login (planning v2 wave 2, stream F; review F-1): the real token never enters the
/// agent's container. `stage` reads only this CLI's login from where the CLI keeps it on the Mac
/// and returns a `AgentProxyPlan`: the token and the one API host for the turn's proxy
/// container (`fd-proxy-init`), which sets the auth header on the way out, and for the agent a
/// placeholder login of the same shape plus the settings that point the CLI at the proxy.
/// Measured (scripts/agent-proxy-spike.sh, 2026-11-04): claude, codex and grok answer that way
/// with no route to the internet; codex only over HTTPS (the proxy's per-turn CA).
public struct AgentLogin: Sendable {
    /// The keychain item's secret for a service name, or nil. Claude and agy keep their logins there.
    let keychain: @Sendable (String) -> Data?
    let now: @Sendable () -> Date
    /// The CLI's home on the Mac when no variable names it.
    let userHome: String
    /// Has the agent's own CLI on the Mac refresh its login, given the turn's environment. agy
    /// alone: its Google access token lives an hour, so one is usually short of `minimumLife`.
    let refresh: @Sendable (AgentID, [String: String]) -> Void

    public init(keychain: @escaping @Sendable (String) -> Data?, now: @escaping @Sendable () -> Date = Date.init,
                userHome: String = AgentSandbox.accountHome.path,
                refresh: @escaping @Sendable (AgentID, [String: String]) -> Void = { _, _ in }) {
        self.keychain = keychain; self.now = now; self.userHome = userHome; self.refresh = refresh
    }

    public static let system = AgentLogin(keychain: AgentLogin.readKeychain, refresh: AgentLogin.refreshOnMac)

    /// agy's keychain item (go-keyring's): service `gemini`, account `antigravity`, its secret
    /// `go-keyring-base64:` and the base64 of `{"token":{access_token, refresh_token, expiry, …},
    /// "auth_method", "id_token_email"}` (read 2026-11-26, agy 1.5.17).
    public static let geminiService = "gemini"
    /// Where agy on Linux keeps the same JSON when there is no D-Bus session (a container),
    /// relative to the home (traced 2026-11-26, agy 1.5.0).
    public static let geminiTokenFile = ".gemini/antigravity-cli/antigravity-oauth-token"

    /// agy's hosts and paths, measured 2026-11-26 (agy 1.5.0, a real turn and its sign-in check,
    /// each path refused in turn until the turn failed): the Cloud Code API's set-up, model list
    /// and streamed generation, and the account's user info on `www.googleapis.com`. Its
    /// telemetry (`play.googleapis.com/log`), experiments (`listExperiments`), trajectory sharing
    /// (`writeTrajectoryAcls`), AI Code config, quota summary and profile picture are refused or
    /// unresolvable, and it still answers.
    public static let geminiUpstream = "daily-cloudcode-pa.googleapis.com"
    public static let geminiAccountHost = "www.googleapis.com"
    public static let geminiAccountPaths = ["GET ^/oauth2/v2/userinfo$"]

    /// `agy models` on the Mac, which refreshes an expired or expiring token in its keychain item
    /// and lists the models: no model turn, nothing written but agy's own state. Signed out it
    /// exits 1 without starting a sign-in (`GeminiProfile.signInCheck`, probed).
    @Sendable public static func refreshOnMac(_ agent: AgentID, environment: [String: String]) {
        guard agent == .gemini else { return }
        // agy's installer puts it in ~/.local/bin, which a launched app's PATH may lack.
        let path = [environment["PATH"], ProcessInfo.processInfo.environment["PATH"], AgentSandbox.accountHome.path + "/.local/bin"]
            .compactMap { $0 }.joined(separator: ":")
        let found = path.split(separator: ":").map { "\($0)/\(GeminiProfile().binaryName)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let agy = found else { return }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        env["HOME"] = AgentSandbox.accountHome.path
        _ = AgentContainerRuntime.bounded(agy, ["models"], environment: env, timeout: 60)
    }

    /// A login whose access token ends sooner than this is not handed to the proxy, which cannot
    /// refresh it: the agent is refused until its CLI has refreshed it on the Mac.
    public static let minimumLife: TimeInterval = 30 * 60

    /// agy's token is renewed during the turn (`AgentTokenRenewal`), so it need only outlast the
    /// turn's start. Its CLI takes a new one only in the last minutes of the old one's hour
    /// (`geminiRefreshWindow`), so refusing tokens with under 30 minutes left refused every Gemini
    /// seat for half of each hour: Polish 5 of an Quarry intake halted on it at 22:05 on
    /// 2026-11-27, its token valid until 22:31.
    public static let geminiMinimumLife: TimeInterval = 2 * 60

    /// How long before its token's expiry `agy models` on the Mac takes a new one. Earlier, it
    /// keeps the token it has. Measured on agy 1.5.18, 2026-11-27, `agy models` every 20 s: it kept
    /// the token with 5 min 15 s left and took a new hour-long one with 4 min 55 s left.
    public static let geminiRefreshWindow: TimeInterval = 5 * 60

    public static func minimumLife(for agent: AgentID) -> TimeInterval { agent == .gemini ? geminiMinimumLife : minimumLife }

    /// Re-review NEW-2: the only paths each CLI's proxy passes on, each `<ANY|GET> <regex>`: the
    /// regex anchored, with no backslash or brace (`fd-proxy-init` refuses them); `GET` passes
    /// that method alone and no query string. Every other path on the host gets a 403
    /// at the proxy. Measured 2026-11-04 with the proxy logging paths only, one real turn each
    /// (`scripts/agent-proxy-spike.sh`), and kept to the inference paths a turn needs:
    /// - claude 2.1.318: `POST /v1/messages` (plus `count_tokens`, the same API). Never
    ///   `/v1/code/*`, `/v1/environments`, `/v1/files` or `/api/oauth/*`.
    /// - codex 0.166.0: `codex/responses` (a websocket) and the models list, and exactly
    ///   `GET /backend-api/wham/accounts/check` with no query (its routing check: measured, it
    ///   answers only once that goes through; F-R18, the maintainer's ruling). Every other `wham/*` path
    ///   (cloud tasks, remote-control enrolment, credits, settings) is refused, as are its plugin,
    ///   MCP and analytics calls, and it still answers.
    /// - grok 1.0.30: `POST /v1/responses`, `GET /v1/models` and `/v1/settings`. Its session
    ///   sync, traces, feedback config and bundle archive are refused, and it still answers.
    /// - opencode 1.18.34: `POST /zen/v1/chat/completions` and `/zen/v1/responses` (its title model).
    public static let allowedPaths: [AgentID: [String]] = [
        .claude: ["ANY ^/v1/messages$", "ANY ^/v1/messages/count_tokens$"],
        .codex: ["ANY ^/backend-api/codex/responses$", "ANY ^/backend-api/codex/models$", "GET ^/backend-api/wham/accounts/check$"],
        .grok: ["ANY ^/v1/responses$", "ANY ^/v1/models$", "ANY ^/v1/settings$"],
        .opencode: ["ANY ^/zen/v1/chat/completions$", "ANY ^/zen/v1/responses$"],
        .gemini: ["ANY ^/v1internal:(loadCodeAssist|fetchAvailableModels|fetchUserInfo|fetchAdminControls|streamGenerateContent)$"],
    ]

    /// Review H-1: where each CLI opens a WebSocket through the proxy. Codex alone, on its
    /// responses stream (measured: its turns run over that websocket). No other CLI tunnels.
    public static let upgradePaths: [AgentID: [String]] = [
        .codex: ["^/backend-api/codex/responses$"],
    ]

    /// The value every placeholder login carries where the token goes.
    public static let placeholder = "fd-placeholder"

    /// Claude's keychain item: "Claude Code-credentials", suffixed with the first 8 hex of
    /// sha256(CLAUDE_CONFIG_DIR) when that is set (measured against the keychain).
    public static func claudeService(configDirectory: String?) -> String {
        guard let configDirectory, !configDirectory.isEmpty else { return "Claude Code-credentials" }
        let digest = SHA256.hash(data: Data(configDirectory.utf8)).map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-" + digest.prefix(8)
    }

    /// The turn's proxy plan for `agent`. Throws `loginUnavailable` when there is no login, it
    /// can't be read, it is about to expire, or the CLI can't work through the proxy.
    public func stage(_ agent: AgentID, environment: [String: String], arguments: [String]) throws(AgentContainerError) -> AgentProxyPlan {
        func home(_ key: String, _ fallback: String) -> String {
            environment[key].flatMap { $0.isEmpty ? nil : $0 } ?? (userHome + "/" + fallback)
        }
        func json(_ object: Any) -> Data {
            (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        }
        let far = 4_102_444_800 // 2100-01-01: the placeholder never looks expired
        switch agent {
        case .claude:
            let service = Self.claudeService(configDirectory: environment[ClaudeProfile.homeEnvironmentKey])
            guard let item = keychain(service) else { throw .loginUnavailable(agent, "no keychain login (\(service))") }
            let oauth = try Self.object(agent, try Self.withoutRefresh(agent, item, now: now()))["claudeAiOauth"] as? [String: Any] ?? [:]
            guard let token = oauth["accessToken"] as? String else { throw .loginUnavailable(agent, "its login holds no access token") }
            var shape = oauth.filter { ["scopes", "subscriptionType", "rateLimitTier"].contains($0.key) }
            shape["accessToken"] = Self.placeholder
            shape["expiresAt"] = far * 1000
            return AgentProxyPlan(upstream: "api.anthropic.com", token: token,
                                  environment: ["ANTHROPIC_BASE_URL": "http://fd-proxy:8080",
                                                "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"],
                                  placeholders: [".claude/.credentials.json": json(["claudeAiOauth": shape])],
                                  allowedPaths: Self.allowedPaths[.claude] ?? [])
        case .codex:
            let auth = try Self.object(agent, try Self.withoutRefresh(agent, try Self.read(agent, home(CodexProfile.homeEnvironmentKey, ".codex") + "/auth.json"), now: now()))
            guard let tokens = auth["tokens"] as? [String: Any], let token = tokens["access_token"] as? String else {
                throw .loginUnavailable(agent, "only a ChatGPT login can go through Flight Deck's login proxy")
            }
            // The claims codex reads (account, plan), in unsigned tokens that authenticate nothing.
            let claims = (tokens["id_token"] as? String).flatMap(Self.jwtClaims)?["https://api.openai.com/auth"] as? [String: Any] ?? [:]
            let kept = claims.filter { ["chatgpt_account_id", "chatgpt_plan_type", "chatgpt_user_id"].contains($0.key) }
            let fake = Self.unsignedJWT(["exp": far, "https://api.openai.com/auth": kept])
            var placeholderTokens: [String: Any] = ["access_token": fake, "id_token": fake, "refresh_token": ""]
            if let account = tokens["account_id"] { placeholderTokens["account_id"] = account }
            return AgentProxyPlan(upstream: "chatgpt.com", token: token,
                                  environment: ["SSL_CERT_FILE": "/tmp/fd-ca-bundle.pem"],
                                  arguments: ["-c", "chatgpt_base_url=\"https://fd-proxy:8443/backend-api/\""],
                                  placeholders: [".codex/auth.json": json(["auth_mode": "chatgpt", "last_refresh": "2099-01-01T00:00:00Z",
                                                                           "tokens": placeholderTokens])],
                                  allowedPaths: Self.allowedPaths[.codex] ?? [], upgradePaths: Self.upgradePaths[.codex] ?? [])
        case .grok:
            let auth = try Self.object(agent, try Self.withoutRefresh(agent, try Self.read(agent, home(GrokProfile.homeEnvironmentKey, ".grok") + "/auth.json"), now: now()))
            guard let (name, value) = auth.first, var entry = value as? [String: Any], let token = entry["key"] as? String else {
                throw .loginUnavailable(agent, "its login holds no key")
            }
            entry["key"] = Self.placeholder
            entry["expires_at"] = "2099-01-01T00:00:00.000000Z"
            return AgentProxyPlan(upstream: "cli-chat-proxy.grok.com", token: token,
                                  environment: ["GROK_CLI_CHAT_PROXY_BASE_URL": "http://fd-proxy:8080/v1"],
                                  placeholders: [".grok/auth.json": json([name: entry])],
                                  allowedPaths: Self.allowedPaths[.grok] ?? [])
        case .opencode:
            let model = Self.model(arguments) ?? ""
            guard model.hasPrefix("opencode/") else {
                // Stream I: a model of another provider is the user's local model, or refused.
                if let local = try AgentLocalModel.provider(model: Self.model(arguments), environment: environment, userHome: userHome) {
                    return try Self.localPlan(local, environment: environment)
                }
                throw .loginUnavailable(agent, "only OpenCode's own models can go through Flight Deck's login proxy (\(model))")
            }
            var token: String?
            let file = home(OpenCodeProfile.homeEnvironmentKey, ".local/share") + "/opencode/auth.json"
            if FileManager.default.fileExists(atPath: file),
               let only = try Self.openCodeProvider(try Self.read(agent, file), model: model, now: now()),
               let entry = try Self.object(agent, only)["opencode"] as? [String: Any] {
                token = entry["key"] as? String ?? entry["access"] as? String
            }
            var config = environment["OPENCODE_CONFIG_CONTENT"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any] ?? [:]
            var providers = config["provider"] as? [String: Any] ?? [:]
            var opencode = providers["opencode"] as? [String: Any] ?? [:]
            var options = opencode["options"] as? [String: Any] ?? [:]
            options["baseURL"] = "http://fd-proxy:8080/zen/v1"
            if token != nil { options["apiKey"] = Self.placeholder }
            opencode["options"] = options; providers["opencode"] = opencode; config["provider"] = providers
            // Measured: with no route out, its models fetch, default plugins and LSP downloads hang
            // the turn; none is needed for a turn.
            return AgentProxyPlan(upstream: "opencode.ai", token: token,
                                  environment: ["OPENCODE_CONFIG_CONTENT": String(decoding: json(config), as: UTF8.self),
                                                "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1",
                                                "OPENCODE_DISABLE_LSP_DOWNLOAD": "1", "OPENCODE_DISABLE_SHARE": "1"],
                                  allowedPaths: Self.allowedPaths[.opencode] ?? [])
        case .gemini:
            func read() throws(AgentContainerError) -> Data {
                guard let item = keychain(Self.geminiService) else { throw .loginUnavailable(agent, "no keychain login (\(Self.geminiService))") }
                guard let login = Self.goKeyring(item) else { throw .loginUnavailable(agent, "its keychain login isn't readable") }
                return login
            }
            let login: Data
            do { login = try Self.withoutRefresh(agent, try read(), now: now()) }
            catch {
                // An hour-long token is usually short of `minimumLife`: agy refreshes it on the Mac.
                refresh(agent, environment)
                login = try Self.withoutRefresh(agent, try read(), now: now())
            }
            var object = try Self.object(agent, login)
            guard var tokenShape = object["token"] as? [String: Any], let token = tokenShape["access_token"] as? String else {
                throw .loginUnavailable(agent, "its login holds no access token")
            }
            let expiry = (tokenShape["expiry"] as? String).flatMap(Self.isoDate)
            tokenShape["access_token"] = Self.placeholder
            tokenShape["refresh_token"] = Self.placeholder
            tokenShape["expiry"] = "2100-01-01T00:00:00Z"
            tokenShape["expires_in"] = Int(Int32.max)
            object["token"] = tokenShape
            // No base-URL setting: agy reaches Google by name, and the proxy answers as Google
            // with its per-turn CA (`byName`). The token file is forced: a container has no
            // D-Bus, and the variable keeps it so if one ever does.
            return AgentProxyPlan(upstream: Self.geminiUpstream, token: token,
                                  environment: ["SSL_CERT_FILE": "/tmp/fd-ca-bundle.pem", "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"],
                                  placeholders: [Self.geminiTokenFile: json(object),
                                                 ".gemini/config/projects/\(GeminiPlanningProject.id).json": GeminiPlanningProject.containerFileContents()],
                                  allowedPaths: Self.allowedPaths[.gemini] ?? [],
                                  otherHosts: [AgentProxyHost(host: Self.geminiAccountHost, allowedPaths: Self.geminiAccountPaths)],
                                  byName: true, renewsBefore: expiry)
        }
    }

    /// The token and expiry of `agent`'s login on the Mac once its CLI has had the chance to
    /// refresh it, for `AgentTokenRenewal`; nil for a CLI the proxy does not renew, or a login
    /// that can't be read. agy alone. Never logs a value.
    public func renewedToken(_ agent: AgentID, environment: [String: String]) -> (token: String, expiry: Date)? {
        guard agent == .gemini else { return nil }
        refresh(agent, environment)
        guard let item = keychain(Self.geminiService), let login = Self.goKeyring(item),
              let object = (try? JSONSerialization.jsonObject(with: login)) as? [String: Any],
              let token = object["token"] as? [String: Any], let access = token["access_token"] as? String, !access.isEmpty,
              let expiry = (token["expiry"] as? String).flatMap(Self.isoDate) else { return nil }
        return (access, expiry)
    }

    /// go-keyring's secret, `go-keyring-base64:<base64>` (or the plain text it stores as itself).
    static func goKeyring(_ item: Data) -> Data? {
        let text = String(decoding: item, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "go-keyring-base64:"
        guard text.hasPrefix(prefix) else { return text.hasPrefix("{") ? Data(text.utf8) : nil }
        return Data(base64Encoded: String(text.dropFirst(prefix.count)))
    }

    /// Stream I: an opencode turn on the user's local model. The proxy's upstream is the base URL
    /// the user's config gives (loopback only), its allow-list the chat and models paths, and no
    /// token. The agent's config holds the provider's SDK, name and models, its base URL pointed at
    /// the proxy, and no key or header of the user's. A model that is down refuses the turn here,
    /// naming its URL: never a fallback.
    static func localPlan(_ local: AgentLocalModel.Provider, environment: [String: String]) throws(AgentContainerError) -> AgentProxyPlan {
        guard local.upstream.answers() else {
            throw .localModelUnavailable("the local model at \(local.upstream.url) (opencode's \"\(local.name)\" provider) is not answering: start it, then try again")
        }
        var config = environment["OPENCODE_CONFIG_CONTENT"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any] ?? [:]
        var providers = config["provider"] as? [String: Any] ?? [:]
        var block = local.block
        block["options"] = ["baseURL": "http://fd-proxy:8080" + local.upstream.basePath]
        providers[local.name] = block
        config["provider"] = providers
        if local.fromConfigDefault { config["model"] = local.model }
        let json = (try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return AgentProxyPlan(upstream: local.upstream.host, token: nil,
                              environment: ["OPENCODE_CONFIG_CONTENT": String(decoding: json, as: UTF8.self),
                                            "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_DEFAULT_PLUGINS": "1",
                                            "OPENCODE_DISABLE_LSP_DOWNLOAD": "1", "OPENCODE_DISABLE_SHARE": "1"],
                              allowedPaths: local.upstream.allowedPaths, local: local.upstream)
    }

    static func object(_ agent: AgentID, _ data: Data) throws(AgentContainerError) -> [String: Any] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw .loginUnavailable(agent, "its login isn't JSON")
        }
        return object
    }

    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        return Data(base64Encoded: payload).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    /// A JWT with `alg: none` and no signature: shaped like a login, worth nothing to any server.
    static func unsignedJWT(_ claims: [String: Any]) -> String {
        func encode(_ object: Any) -> String {
            ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return encode(["alg": "none", "typ": "JWT"]) + "." + encode(claims) + "." + placeholder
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
        let shortest = Self.minimumLife(for: agent)
        if let expiry, expiry.timeIntervalSince(now) < shortest {
            throw .loginUnavailable(agent, "its access token expires in under \(Int(shortest / 60)) minutes")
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
