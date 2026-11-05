import Foundation

/// Stream F's login proxy (`fd-proxy-init`'s nginx configuration), as Swift values, for the
/// micro-VM's in-process proxy (planning v2 wave 2, stream H; `AgentLoginProxy` serves it). The
/// rules are F's, one for one:
/// - one upstream host, never chosen by the agent;
/// - the per-CLI path allow-list (re-review NEW-2): `ANY <regex>`, or `GET <regex>` for GET alone
///   with no query string (F-R18, codex's `wham/accounts/check`);
/// - the path is checked after nginx's normalisation (percent-decoded, dot segments resolved,
///   slashes merged), and that checked path is the one sent upstream (re-review 2, H-1);
/// - `Host` and `Authorization` rewritten; every other credential header dropped;
/// - `Connection: close`, so each request is checked. A WebSocket upgrade is passed only on a
///   path the plan names (`upgradePaths`: codex's responses stream), and the proxy tunnels it
///   only once the upstream answers 101 (review H-1);
/// - only refusals are logged, by method and normalised path.
/// Stream I adds a local upstream (`AgentProxyPlan.local`): the user's model on this Mac's
/// loopback, its allow-list the chat and models paths (`POST <regex>`: POST alone, no query), no
/// token, and only an allow-list of headers (review I, H-1: Headroom obeys `X-Headroom-Base-Url`
/// and friends): `Content-Type`, `Accept`, `User-Agent` and the body's framing. A browser's request
/// (`Origin`, `Sec-Fetch-*`) is refused, and a chat body must name a configured model (L-3, L-4).
/// A request that isn't plain HTTP/1.1 in origin form (an absolute URI, `CONNECT`, a malformed
/// line or header, two framings) is refused: nginx answers those with a 400, never upstream.
public struct AgentProxyRules: Sendable {
    public enum Method: String, Sendable { case any = "ANY", get = "GET", post = "POST" }

    public struct Rule: Sendable {
        public let method: Method
        public let pattern: String
    }

    public let upstream: String
    let token: String?
    public let rules: [Rule]
    /// Review H-1: the paths where an `Upgrade` is passed (the plan's `upgradePaths`).
    public let upgradePatterns: [String]
    /// Stream I: the loopback upstream, when the plan has one.
    public let local: AgentLocalUpstream?
    /// Review H-2: 32 MiB, the coordinator's figure. The largest body measured from a real turn here
    /// was far smaller (one-word prompts); a long claude thread with images stays well under it.
    /// F's nginx allowed 64m, but buffered nothing; this proxy streams too, and the cap bounds a turn.
    public static let bodyLimit = 32 * 1024 * 1024
    /// Longer request heads are refused (nginx's `large_client_header_buffers` is 4 × 8k).
    public static let headLimit = 64 * 1024

    public enum PlanError: Error, Equatable { case badUpstream, badToken, noAllowedPaths, badRule(String) }

    /// The plan's rules, checked as `fd-proxy-init` checks them: a plain lower-case host, a token
    /// a header can carry, and anchored rules from the same small alphabet.
    public init(_ plan: AgentProxyPlan) throws(PlanError) {
        if let local = plan.local {
            // Stream I: the upstream is the loopback address the base URL named, and it gets no credential.
            guard ["127.0.0.1", "::1"].contains(local.host), plan.upstream == local.host else { throw .badUpstream }
            guard plan.token == nil else { throw .badToken }
        } else {
            guard plan.upstream.range(of: #"^[a-z0-9.-]+$"#, options: .regularExpression) != nil else { throw .badUpstream }
        }
        if let token = plan.token, token.range(of: #"^[A-Za-z0-9._~+/=-]*$"#, options: .regularExpression) == nil { throw .badToken }
        guard !plan.allowedPaths.isEmpty else { throw .noAllowedPaths }
        var rules: [Rule] = []
        for rule in plan.allowedPaths {
            let parts = rule.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 2, let method = Method(rawValue: String(parts[0])),
                  String(parts[1]).range(of: #"^\^/[\]\[A-Za-z0-9/._()|*+?-]*\$$"#, options: .regularExpression) != nil,
                  (try? NSRegularExpression(pattern: String(parts[1]))) != nil,
                  method != .post || plan.local != nil else { throw .badRule(rule) } // nginx knows ANY and GET alone
            rules.append(Rule(method: method, pattern: String(parts[1])))
        }
        for pattern in plan.upgradePaths where pattern.range(of: #"^\^/[\]\[A-Za-z0-9/._()|*+?-]*\$$"#, options: .regularExpression) == nil {
            throw .badRule("upgrade " + pattern)
        }
        upstream = plan.upstream; token = plan.token; self.rules = rules; upgradePatterns = plan.upgradePaths; local = plan.local
    }

    // MARK: - The request

    public enum Body: Equatable, Sendable { case length(Int), chunked }

    /// One request head, parsed strictly: anything nginx would answer with a 400 is nil.
    public struct Request: Sendable {
        public let method: String
        public let target: String
        public let headers: [(name: String, value: String)]
        public let body: Body

        public func header(_ name: String) -> String? { headers.first { $0.name.lowercased() == name }?.value }

        /// `head`: the bytes up to and including the blank line that ends it.
        public static func parse(_ head: Data) -> Request? {
            guard head.count <= AgentProxyRules.headLimit else { return nil }
            var text = String(decoding: head, as: UTF8.self)
            if let end = text.range(of: "\r\n\r\n") { text = String(text[..<end.lowerBound]) }
            var lines = text.components(separatedBy: "\r\n")
            let first = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard first.count == 3, first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0",
                  first[0].range(of: "^[A-Z]+$", options: .regularExpression) != nil,
                  !first[1].isEmpty, first[1].allSatisfy({ $0.isASCII && !$0.isWhitespace && $0 != "\u{7f}" && $0.asciiValue! >= 0x21 })
            else { return nil }
            var headers: [(name: String, value: String)] = []
            for line in lines {
                guard !line.contains("\r"), !line.contains("\n"), !line.hasPrefix(" "), !line.hasPrefix("\t"),
                      let colon = line.firstIndex(of: ":") else { return nil }
                let name = String(line[..<colon])
                guard name.range(of: "^[!#$%&'*+.^_`|~0-9A-Za-z-]+$", options: .regularExpression) != nil else { return nil }
                headers.append((name, line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))))
            }
            let lengths = headers.filter { $0.name.lowercased() == "content-length" }.map(\.value)
            let encodings = headers.filter { $0.name.lowercased() == "transfer-encoding" }.map { $0.value.lowercased() }
            let body: Body
            switch (lengths.count, encodings.count) {
            case (0, 0): body = .length(0)
            case (1, 0):
                guard lengths[0].allSatisfy(\.isASCIIDigitCharacter), let n = Int(lengths[0]), n <= AgentProxyRules.bodyLimit else { return nil }
                body = .length(n)
            case (0, 1) where encodings[0] == "chunked": body = .chunked
            default: return nil
            }
            return Request(method: first[0], target: first[1], headers: headers, body: body)
        }
    }

    // MARK: - The decision

    public enum Decision: Sendable {
        /// The head to send upstream (the body follows as framed), and whether it is an upgrade.
        case forward(Data, upgrade: Bool)
        /// Refused with a 403; the log line is `<method> <normalised path>`.
        case refuse(String)
    }

    /// `bodyLength`: a local chat body the proxy read whole (review I, L-4), sent by length.
    public func decide(_ request: Request, bodyLength: Int? = nil) -> Decision {
        let parts = request.target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0])
        let query = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : nil
        guard request.method != "CONNECT", rawPath.hasPrefix("/"), let path = Self.normalise(rawPath) else {
            return .refuse("\(request.method) \(Self.printable(rawPath))")
        }
        guard let rule = rules.first(where: { path.range(of: $0.pattern, options: .regularExpression) != nil }),
              rule.method == .any || (request.method == rule.method.rawValue && query == nil) else {
            return .refuse("\(request.method) \(Self.printable(path))")
        }
        if local != nil, request.headers.contains(where: { $0.name.lowercased() == "origin" || $0.name.lowercased().hasPrefix("sec-fetch-") }) {
            return .refuse("\(request.method) \(Self.printable(path)) (a browser's request)")
        }
        // Review H-1: an upgrade only where the plan expects one, as a GET with no body. Anywhere
        // else `Upgrade` is dropped and the request closes like any other.
        let upgrade = !(request.header("upgrade") ?? "").isEmpty && request.method == "GET" && request.body == .length(0)
            && upgradePatterns.contains { path.range(of: $0, options: .regularExpression) != nil }
        let dropped: Set<String> = ["host", "authorization", "proxy-authorization", "x-api-key", "connection", "keep-alive",
                                    "proxy-connection", "te", "upgrade"]
        var lines = ["\(request.method) \(Self.encode(path))\(query.map { "?" + $0 } ?? "") HTTP/1.1", "Host: \(local?.hostHeader ?? upstream)"]
        if let token { lines.append("Authorization: Bearer \(token)") }
        if local != nil {
            // Review I, H-1: the local endpoint gets these headers and no other, the framing last.
            let kept: Set<String> = ["content-type", "accept", "user-agent"]
            lines += request.headers.filter { kept.contains($0.name.lowercased()) }.map { "\($0.name): \($0.value)" }
            if let bodyLength { lines.append("Content-Length: \(bodyLength)") }
            else if request.body == .chunked { lines.append("Transfer-Encoding: chunked") }
            else if case .length(let n) = request.body, request.header("content-length") != nil { lines.append("Content-Length: \(n)") }
        } else {
            lines += request.headers.filter { !dropped.contains($0.name.lowercased()) }.map { "\($0.name): \($0.value)" }
        }
        if upgrade, let value = request.header("upgrade") { lines += ["Upgrade: \(value)", "Connection: upgrade"] } else { lines.append("Connection: close") }
        return .forward(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8), upgrade: upgrade)
    }

    /// Review I, L-4: why a local chat body is refused, or nil.
    public func localBodyRefusal(_ body: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return "a body that isn't a JSON object" }
        guard let model = object["model"] as? String else { return "a body that names no model" }
        guard let models = local?.models, models.contains(model) else { return "model \(Self.printable(model)) not configured" }
        return nil
    }

    /// nginx's `$uri`: percent-decoded, `.` and `..` resolved, slashes merged, a trailing slash
    /// kept. Nil for a bad escape, a NUL, or a `..` above the root (nginx: 400).
    public static func normalise(_ raw: String) -> String? {
        var bytes: [UInt8] = []
        var it = Array(raw.utf8)[...]
        while let byte = it.popFirst() {
            if byte == UInt8(ascii: "%") {
                guard it.count >= 2, let value = UInt8(String(decoding: it.prefix(2), as: UTF8.self), radix: 16) else { return nil }
                it = it.dropFirst(2)
                bytes.append(value)
            } else {
                bytes.append(byte)
            }
        }
        guard !bytes.contains(0), bytes.first == UInt8(ascii: "/"), let decoded = String(bytes: bytes, encoding: .utf8) else { return nil }
        var stack: [Substring] = []
        let segments = decoded.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        for segment in segments {
            switch segment {
            case "", ".": continue
            case "..": guard stack.popLast() != nil else { return nil }
            default: stack.append(segment)
            }
        }
        let trailing = decoded.count > 1 && (decoded.hasSuffix("/") || decoded.hasSuffix("/.") || decoded.hasSuffix("/.."))
        let joined = "/" + stack.joined(separator: "/")
        return trailing && joined != "/" ? joined + "/" : joined
    }

    /// A path for the request line: every byte outside RFC 3986's path characters escaped.
    static func encode(_ path: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/!$&'()*+,;=:@")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? "/"
    }

    /// A path for the refusal log: printable ASCII only, at most 200 characters.
    static func printable(_ path: String) -> String {
        String(String(path.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 && $0.value < 0x7f ? Character($0) : "?" }).prefix(200))
    }

    // MARK: - Chunked bodies

    /// Follows a chunked body byte by byte, so the proxy forwards exactly the body and never a
    /// pipelined request after it. Review H-5: every line ends in CRLF (a bare LF anywhere is
    /// invalid, a 400), and the trailers are withheld: the proxy forwards the chunks up to the
    /// last-chunk line `0\r\n` and ends the body with its own `\r\n`, as F's nginx re-frames it.
    public struct ChunkReader: Sendable {
        /// `more`: forward this byte. `withheld`: a trailer byte, not forwarded. `done`: the body
        /// ended (send the final CRLF). `invalid`: refuse the request.
        public enum Step: Equatable, Sendable { case more, withheld, done, invalid }
        enum State { case size, extensionText, sizeLF, data, dataCR, dataLF, trailerStart, trailerLine, trailerLF, endLF }
        var state = State.size
        /// The next byte fed is body data (not framing): what a proxy that reads a body whole keeps.
        public var atData: Bool { state == .data }
        var size = 0
        var sizeDigits = 0
        var remaining = 0
        var total = 0
        var lineLength = 0

        public init() {}

        public mutating func feed(_ byte: UInt8) -> Step {
            lineLength += 1
            guard lineLength <= 8192 else { return .invalid }
            switch state {
            case .size:
                if let digit = Self.hex(byte) {
                    sizeDigits += 1
                    guard sizeDigits <= 8 else { return .invalid }
                    size = size * 16 + digit
                } else if byte == UInt8(ascii: ";") || byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t"), sizeDigits > 0 {
                    state = .extensionText
                } else if byte == UInt8(ascii: "\r"), sizeDigits > 0 {
                    state = .sizeLF
                } else {
                    return .invalid
                }
            case .extensionText:
                if byte == UInt8(ascii: "\r") { state = .sizeLF } else if byte == UInt8(ascii: "\n") { return .invalid }
            case .sizeLF:
                guard byte == UInt8(ascii: "\n") else { return .invalid }
                total += size
                guard total <= AgentProxyRules.bodyLimit else { return .invalid }
                remaining = size
                lineLength = 0
                state = size == 0 ? .trailerStart : .data
            case .data:
                remaining -= 1
                lineLength = 0
                if remaining == 0 { state = .dataCR }
            case .dataCR:
                guard byte == UInt8(ascii: "\r") else { return .invalid }
                state = .dataLF
            case .dataLF:
                guard byte == UInt8(ascii: "\n") else { return .invalid }
                size = 0; sizeDigits = 0; lineLength = 0
                state = .size
            case .trailerStart:
                if byte == UInt8(ascii: "\r") { state = .endLF } else if byte == UInt8(ascii: "\n") { return .invalid } else { state = .trailerLine }
                return .withheld
            case .trailerLine:
                if byte == UInt8(ascii: "\r") { state = .trailerLF } else if byte == UInt8(ascii: "\n") { return .invalid }
                return .withheld
            case .trailerLF:
                guard byte == UInt8(ascii: "\n") else { return .invalid }
                lineLength = 0
                state = .trailerStart
                return .withheld
            case .endLF:
                return byte == UInt8(ascii: "\n") ? .done : .invalid
            }
            return .more
        }

        static func hex(_ byte: UInt8) -> Int? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): Int(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): Int(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): Int(byte - UInt8(ascii: "A")) + 10
            default: nil
            }
        }
    }
}

private extension Character {
    var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}
