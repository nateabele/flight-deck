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
                  String(parts[1]).range(of: #"^\^/[\]\[A-Za-z0-9/._:()|*+?-]*\$$"#, options: .regularExpression) != nil,
                  (try? NSRegularExpression(pattern: String(parts[1]))) != nil,
                  method != .post || plan.local != nil else { throw .badRule(rule) } // nginx knows ANY and GET alone
            rules.append(Rule(method: method, pattern: String(parts[1])))
        }
        for pattern in plan.upgradePaths where pattern.range(of: #"^\^/[\]\[A-Za-z0-9/._:()|*+?-]*\$$"#, options: .regularExpression) == nil {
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
    /// Re-review I, 1 and 2: one streaming pass over the bytes, no object graph (`BodyScan`). The
    /// body must be strict UTF-8 JSON, one object and nothing after it, with exactly one key that
    /// case-folds to `model`, spelled `model`, whose string value is a configured model, compared
    /// as UTF-8 bytes. Python (Headroom) and Go (Ollama) keep the last of duplicate keys and Go
    /// folds case, so anything they could read differently is refused; a clean body goes on as it came.
    public func localBodyRefusal(_ body: Data) -> String? {
        let scanned: Result<[UInt8], BodyScan.Refusal> = body.withUnsafeBytes { raw in
            var scan = BodyScan(raw)
            do throws(BodyScan.Refusal) { return .success(try scan.model()) } catch { return .failure(error) }
        }
        switch scanned {
        case .failure(let refusal): return refusal.why
        case .success(let model):
            guard let models = local?.models, models.contains(where: { Array($0.utf8) == model }) else {
                return "model \(Self.printable(String(decoding: model, as: UTF8.self))) not configured"
            }
            return nil
        }
    }

    /// The scanner behind `localBodyRefusal`: RFC 8259 JSON, checked iteratively (nesting at
    /// most 256 deep), every string's escapes decoded and its surrogates paired.
    struct BodyScan {
        struct Refusal: Error { let why: String }
        let b: UnsafeRawBufferPointer
        var i = 0
        init(_ bytes: UnsafeRawBufferPointer) { b = bytes }

        static let bad = Refusal(why: "a body that isn't strict JSON")
        static let modelKey = Array("model".utf8)

        mutating func model() throws(Refusal) -> [UInt8] {
            guard Self.validUTF8(b) else { throw Refusal(why: "a body that isn't UTF-8") }
            var found: [UInt8]?
            space()
            try expect(UInt8(ascii: "{"))
            space()
            if peek == UInt8(ascii: "}") { i += 1 } else {
                while true {
                    space()
                    guard peek == UInt8(ascii: "\"") else { throw Self.bad }
                    let (key, keyFits) = try string(keep: 64)
                    space()
                    try expect(UInt8(ascii: ":"))
                    if keyFits, Self.foldsToModel(key) {
                        guard key == Self.modelKey else { throw Refusal(why: "a body with a key that case-folds to model") }
                        guard found == nil else { throw Refusal(why: "a body with two model keys") }
                        space()
                        guard peek == UInt8(ascii: "\"") else { throw Refusal(why: "a body whose model isn't a string") }
                        let (value, fits) = try string(keep: 512)
                        guard fits else { throw Refusal(why: "a body whose model is too long") }
                        found = value
                    } else {
                        try skipValue()
                    }
                    space()
                    if peek == UInt8(ascii: ",") { i += 1; continue }
                    try expect(UInt8(ascii: "}"))
                    break
                }
            }
            space()
            guard i == b.count else { throw Refusal(why: "a body with something after its object") }
            guard let found else { throw Refusal(why: "a body that names no model") }
            return found
        }

        var peek: UInt8? { i < b.count ? b[i] : nil }

        mutating func space() { while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0a || b[i] == 0x0d { i += 1 } }

        mutating func expect(_ c: UInt8) throws(Refusal) { guard peek == c else { throw Self.bad }; i += 1 }

        static func foldsToModel(_ key: [UInt8]) -> Bool {
            guard key.count <= 64, let text = String(bytes: key, encoding: .utf8) else { return false }
            return text.lowercased() == "model" || text.uppercased() == "MODEL"
        }

        /// A string at `i` (its opening quote), decoded; the first `keep` bytes are returned, and
        /// whether it all fit.
        mutating func string(keep: Int) throws(Refusal) -> ([UInt8], Bool) {
            i += 1
            var out: [UInt8] = []
            var fits = true
            func add(_ bytes: [UInt8]) { if out.count + bytes.count <= keep { out += bytes } else { fits = false } }
            while true {
                guard let c = peek else { throw Self.bad }
                i += 1
                if c == UInt8(ascii: "\"") { return (out, fits) }
                if c < 0x20 { throw Self.bad }
                guard c == UInt8(ascii: "\\") else { add([c]); continue }
                guard let e = peek else { throw Self.bad }
                i += 1
                switch e {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): add([e])
                case UInt8(ascii: "b"): add([0x08])
                case UInt8(ascii: "f"): add([0x0c])
                case UInt8(ascii: "n"): add([0x0a])
                case UInt8(ascii: "r"): add([0x0d])
                case UInt8(ascii: "t"): add([0x09])
                case UInt8(ascii: "u"):
                    var scalar = try hex4()
                    if (0xD800...0xDBFF).contains(scalar) {
                        guard peek == UInt8(ascii: "\\"), i + 1 < b.count, b[i + 1] == UInt8(ascii: "u") else { throw Self.bad }
                        i += 2
                        let low = try hex4()
                        guard (0xDC00...0xDFFF).contains(low) else { throw Self.bad }
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(scalar) {
                        throw Self.bad
                    }
                    guard let unicode = Unicode.Scalar(scalar) else { throw Self.bad }
                    add(Array(String(Character(unicode)).utf8))
                default: throw Self.bad
                }
            }
        }

        mutating func hex4() throws(Refusal) -> UInt32 {
            guard i + 4 <= b.count else { throw Self.bad }
            var v: UInt32 = 0
            for _ in 0..<4 {
                let c = b[i]
                let d: UInt32
                switch c {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): d = UInt32(c - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): d = UInt32(c - UInt8(ascii: "a")) + 10
                case UInt8(ascii: "A")...UInt8(ascii: "F"): d = UInt32(c - UInt8(ascii: "A")) + 10
                default: throw Self.bad
                }
                v = v << 4 | d
                i += 1
            }
            return v
        }

        mutating func digits() throws(Refusal) {
            guard let c = peek, c >= UInt8(ascii: "0"), c <= UInt8(ascii: "9") else { throw Self.bad }
            while let c = peek, c >= UInt8(ascii: "0"), c <= UInt8(ascii: "9") { i += 1 }
        }

        mutating func number() throws(Refusal) {
            if peek == UInt8(ascii: "-") { i += 1 }
            if peek == UInt8(ascii: "0") { i += 1 } else { try digits() }
            if peek == UInt8(ascii: ".") { i += 1; try digits() }
            if peek == UInt8(ascii: "e") || peek == UInt8(ascii: "E") {
                i += 1
                if peek == UInt8(ascii: "+") || peek == UInt8(ascii: "-") { i += 1 }
                try digits()
            }
        }

        mutating func literal(_ word: String) throws(Refusal) {
            for c in word.utf8 { try expect(c) }
        }

        /// One value of any kind, its containers followed with a stack, never recursion.
        mutating func skipValue() throws(Refusal) {
            var stack: [UInt8] = []
            while true {
                space()
                guard let c = peek else { throw Self.bad }
                switch c {
                case UInt8(ascii: "\""): _ = try string(keep: 0)
                case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): try number()
                case UInt8(ascii: "t"): try literal("true")
                case UInt8(ascii: "f"): try literal("false")
                case UInt8(ascii: "n"): try literal("null")
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    i += 1
                    space()
                    let close = c == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                    if peek == close { i += 1; break }
                    guard stack.count < 256 else { throw Refusal(why: "a body nested too deep") }
                    stack.append(c)
                    if c == UInt8(ascii: "{") { try member() }
                    continue
                default: throw Self.bad
                }
                // A value ended: a comma goes on to the next one, a bracket closes its container.
                while let top = stack.last {
                    space()
                    if peek == UInt8(ascii: ",") {
                        i += 1
                        if top == UInt8(ascii: "{") { try member() }
                        break
                    }
                    try expect(top == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]"))
                    stack.removeLast()
                }
                if stack.isEmpty { return }
            }
        }

        /// An object member's key and colon; its value follows.
        mutating func member() throws(Refusal) {
            space()
            guard peek == UInt8(ascii: "\"") else { throw Self.bad }
            _ = try string(keep: 0)
            space()
            try expect(UInt8(ascii: ":"))
        }

        /// Strict UTF-8: no overlong form, no surrogate, nothing past U+10FFFF.
        static func validUTF8(_ b: UnsafeRawBufferPointer) -> Bool {
            var i = 0
            while i < b.count {
                let c = b[i]
                if c < 0x80 { i += 1; continue }
                let need: Int, low: UInt8, high: UInt8
                switch c {
                case 0xC2...0xDF: need = 1; low = 0x80; high = 0xBF
                case 0xE0: need = 2; low = 0xA0; high = 0xBF
                case 0xE1...0xEC, 0xEE...0xEF: need = 2; low = 0x80; high = 0xBF
                case 0xED: need = 2; low = 0x80; high = 0x9F
                case 0xF0: need = 3; low = 0x90; high = 0xBF
                case 0xF1...0xF3: need = 3; low = 0x80; high = 0xBF
                case 0xF4: need = 3; low = 0x80; high = 0x8F
                default: return false
                }
                guard i + need < b.count else { return false }
                guard b[i + 1] >= low, b[i + 1] <= high else { return false }
                for k in 2...max(2, need) where k <= need { guard b[i + k] >= 0x80, b[i + k] <= 0xBF else { return false } }
                i += need + 1
            }
            return true
        }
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
