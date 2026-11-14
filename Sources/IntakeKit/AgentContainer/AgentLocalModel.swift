import Darwin
import Foundation

/// A local model's endpoint on this Mac (planning v2 wave 2, stream I): the one upstream an
/// opencode turn on a provider other than `opencode` reaches, through Flight Deck's own login
/// proxy and nowhere else. Only `http` or `https` to `localhost`, `127.0.0.1` or `::1` (any port)
/// is accepted, and `localhost` is taken as 127.0.0.1 here, never asked of DNS. A LAN box, a
/// remote API, or a name that merely resolves to loopback is refused.
public struct AgentLocalUpstream: Codable, Sendable, Equatable {
    /// The base URL as the user's config spells it, for every message that names it.
    public var url: String
    public var tls: Bool
    /// `127.0.0.1` or `::1`: an address, never a name.
    public var host: String
    public var port: UInt16
    /// The base URL's path, no trailing slash: `/v1`, or empty.
    public var basePath: String
    /// Review I, L-4: the provider's configured model names (without `provider/`), the only ones
    /// a chat body may name. Nil or empty: none.
    public var models: [String]? = nil

    public var hostHeader: String { (host.contains(":") ? "[\(host)]" : host) + ":\(port)" }

    /// Decision 3, the whole allow-list: exactly `POST <base>/chat/completions` and
    /// `GET <base>/models`, neither with a query string. A dot in the base matches a dot alone.
    public var allowedPaths: [String] {
        let base = basePath.replacingOccurrences(of: ".", with: "[.]")
        return ["POST ^\(base)/chat/completions$", "GET ^\(base)/models$"]
    }

    /// `url`, if it is a loopback HTTP endpoint; else why not.
    public static func parse(_ url: String) throws(AgentContainerError) -> AgentLocalUpstream {
        func refuse(_ why: String) -> AgentContainerError {
            .localModelUnavailable("the base URL \(url.isEmpty ? "(empty)" : url) \(why): only http or https to localhost, 127.0.0.1 or ::1 "
                                   + "on this Mac's loopback can go through Flight Deck's proxy")
        }
        let lower = url.lowercased()
        let tls: Bool
        if lower.hasPrefix("http://") { tls = false } else if lower.hasPrefix("https://") { tls = true } else { throw refuse("is not http or https") }
        let rest = url.dropFirst(tls ? 8 : 7)
        let authority = rest.prefix { $0 != "/" }
        let path = String(rest.dropFirst(authority.count))
        guard !authority.isEmpty, !authority.contains(where: { "@%\\?#".contains($0) || $0.isWhitespace }) else {
            throw refuse("has a user, an escape or no host")
        }
        let host: String, portText: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { throw refuse("has a malformed IPv6 host") }
            host = String(authority[authority.index(after: authority.startIndex)..<close]).lowercased()
            let after = authority[authority.index(after: close)...]
            guard after.isEmpty || after.hasPrefix(":") else { throw refuse("has a malformed IPv6 host") }
            portText = after.isEmpty ? nil : after.dropFirst()
        } else {
            let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            host = String(parts[0]).lowercased()
            portText = parts.count > 1 ? parts[1] : nil
        }
        let address: String
        switch host {
        case "localhost", "127.0.0.1": address = "127.0.0.1"
        case "::1": address = "::1"
        default: throw refuse("is not on this Mac's loopback")
        }
        let port: UInt16
        if let portText {
            guard (1...5).contains(portText.count), portText.allSatisfy({ $0.isASCII && $0.isNumber }), let n = UInt16(portText), n > 0 else {
                throw refuse("has a bad port")
            }
            port = n
        } else {
            port = tls ? 443 : 80
        }
        // The path: plain segments only, so the allow-list built from it is exact.
        guard path.range(of: #"^[A-Za-z0-9/._-]*$"#, options: .regularExpression) != nil else { throw refuse("has a query, a fragment or an escape in its path") }
        var segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        if segments.last == "" { segments = segments.dropLast() }
        guard !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { throw refuse("has an empty, . or .. segment in its path") }
        return AgentLocalUpstream(url: url, tls: tls, host: address, port: port, basePath: segments.map { "/" + $0 }.joined())
    }

    /// Whether something accepts a TCP connection at the upstream within `timeout` seconds.
    public func answers(timeout: TimeInterval = 2) -> Bool {
        let six = host.contains(":")
        let fd = socket(six ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var result: Int32
        if six {
            var address = sockaddr_in6()
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            address.sin6_addr = in6addr_loopback
            result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&poller, 1, Int32(timeout * 1000)) == 1 else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
    }
}

/// The user's opencode config, read the way opencode 1.18.34 reads it (measured 2026-11-05 with
/// stand-in servers, one real `opencode run` each): in the config folder (`$XDG_CONFIG_HOME/opencode`,
/// else `~/.config/opencode`) `config.json`, then `opencode.json`, then `opencode.jsonc`, then the
/// file `OPENCODE_CONFIG` names, each deep-merged over the last. A project's `opencode.json` and
/// `OPENCODE_CONFIG_CONTENT` come later still; the turn sets the latter, so its proxy base URL
/// wins over anything a repo says. Read only, never written.
public enum AgentLocalModel {
    /// The provider a turn's model belongs to, from the user's config.
    public struct Provider: @unchecked Sendable {
        public let name: String
        /// `provider/model`.
        public let model: String
        /// The model came from the config's `model`, not from `-m`.
        public let fromConfigDefault: Bool
        public let upstream: AgentLocalUpstream
        /// The provider's block as the agent gets it: its `npm`, `name` and `models`; no option but
        /// the base URL, which the caller sets (no key or header ever reaches the agent).
        public let block: [String: Any]
    }

    /// The only SDK whose chat path the allow-list names (`<base>/chat/completions`).
    public static let compatibleSDK = "@ai-sdk/openai-compatible"

    /// The merged config and the files it came from, in merge order.
    public static func userConfig(environment: [String: String], userHome: String) -> (merged: [String: Any], files: [String]) {
        let configHome = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (userHome + "/.config")
        var paths = ["config.json", "opencode.json", "opencode.jsonc"].map { configHome + "/opencode/" + $0 }
        if let custom = environment["OPENCODE_CONFIG"], !custom.isEmpty { paths.append(custom) }
        var merged: [String: Any] = [:], files: [String] = []
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path), let object = jsonc(data) as? [String: Any] else { continue }
            merged = deepMerge(merged, object)
            files.append(path)
        }
        return (merged, files)
    }

    /// The local provider for `model` (`-m`; nil: the config's `model`), or nil when the model is
    /// OpenCode's own (`opencode/…`: the Zen path). Throws why a local turn can't run.
    public static func provider(model: String?, environment: [String: String], userHome: String) throws(AgentContainerError) -> Provider? {
        let config = userConfig(environment: environment, userHome: userHome)
        let where_ = config.files.isEmpty ? "no opencode config was found" : "in " + config.files.joined(separator: ", ")
        guard let chosen = model ?? (config.merged["model"] as? String), let slash = chosen.firstIndex(of: "/"), slash != chosen.startIndex else {
            throw .localModelUnavailable("the turn names no model, and the opencode config has no default model (\(where_))")
        }
        let name = String(chosen[..<slash])
        if name == "opencode" { return nil }
        guard let block = (config.merged["provider"] as? [String: Any])?[name] as? [String: Any] else {
            throw .localModelUnavailable("there is no \"\(name)\" provider in the opencode config (\(where_))")
        }
        guard (block["npm"] as? String) == compatibleSDK else {
            throw .localModelUnavailable("the \"\(name)\" provider is not OpenAI-compatible (\(compatibleSDK)), the only kind whose chat path Flight Deck's proxy passes")
        }
        let options = block["options"] as? [String: Any] ?? [:]
        guard let base = options["baseURL"] as? String else {
            let hint = options["_baseURL"] != nil ? " (it has `_baseURL`, which opencode ignores: rename it `baseURL`)" : ""
            throw .localModelUnavailable("the \"\(name)\" provider has no options.baseURL\(hint) (\(where_))")
        }
        var upstream = try AgentLocalUpstream.parse(base)
        // Review I, L-2: each model keeps its descriptive fields alone (a per-model `options` or
        // `headers` could hold a key); L-4: their names are the only ones a chat body may name.
        // Re-review I: `id` too, which opencode 1.18.34 sends as the API name (measured), so it is
        // the name a body may carry; else the model's key.
        let described = ["id", "name", "limit", "modalities", "tool_call", "reasoning", "attachment", "temperature", "cost"]
        let models = (block["models"] as? [String: Any] ?? [:]).mapValues { ($0 as? [String: Any] ?? [:]).filter { described.contains($0.key) } }
        upstream.models = models.map { ($0.value["id"] as? String) ?? $0.key }.sorted()
        var kept = block.filter { ["npm", "name"].contains($0.key) }
        kept["models"] = models
        kept["options"] = [String: Any]()
        return Provider(name: name, model: chosen, fromConfigDefault: model == nil, upstream: upstream, block: kept)
    }

    static func deepMerge(_ base: [String: Any], _ over: [String: Any]) -> [String: Any] {
        var out = base
        for (key, value) in over {
            if let a = out[key] as? [String: Any], let b = value as? [String: Any] { out[key] = deepMerge(a, b) } else { out[key] = value }
        }
        return out
    }

    /// JSON with comments (`//`, `/* */`) and trailing commas, as opencode reads `.jsonc` (and any
    /// of its files). Nil when it is not that.
    public static func jsonc(_ data: Data) -> Any? {
        let bytes = Array(data)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0, inString = false
        // Pass one: comments become spaces, strings are copied as they are.
        while i < bytes.count {
            let b = bytes[i]
            if inString {
                out.append(b)
                if b == UInt8(ascii: "\\"), i + 1 < bytes.count { out.append(bytes[i + 1]); i += 2; continue }
                if b == UInt8(ascii: "\"") { inString = false }
                i += 1
            } else if b == UInt8(ascii: "\"") {
                inString = true; out.append(b); i += 1
            } else if b == UInt8(ascii: "/"), i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "/") {
                while i < bytes.count, bytes[i] != UInt8(ascii: "\n") { i += 1 }
            } else if b == UInt8(ascii: "/"), i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "*") {
                i += 2
                while i + 1 < bytes.count, !(bytes[i] == UInt8(ascii: "*") && bytes[i + 1] == UInt8(ascii: "/")) { i += 1 }
                i += 2
                out.append(UInt8(ascii: " "))
            } else {
                out.append(b); i += 1
            }
        }
        // Pass two: a comma whose next token closes an object or array goes.
        var cleaned: [UInt8] = []
        cleaned.reserveCapacity(out.count)
        inString = false
        var j = 0
        while j < out.count {
            let b = out[j]
            if inString {
                cleaned.append(b)
                if b == UInt8(ascii: "\\"), j + 1 < out.count { cleaned.append(out[j + 1]); j += 2; continue }
                if b == UInt8(ascii: "\"") { inString = false }
            } else if b == UInt8(ascii: "\"") {
                inString = true; cleaned.append(b)
            } else if b == UInt8(ascii: ",") {
                var k = j + 1
                while k < out.count, [0x20, 0x09, 0x0a, 0x0d].contains(out[k]) { k += 1 }
                if k >= out.count || (out[k] != UInt8(ascii: "}") && out[k] != UInt8(ascii: "]")) { cleaned.append(b) }
            } else {
                cleaned.append(b)
            }
            j += 1
        }
        return try? JSONSerialization.jsonObject(with: Data(cleaned))
    }
}
