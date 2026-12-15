import Foundation
import SystemConfiguration

/// The last step before a file goes into a bug report's bundle: takes out secrets, people, places
/// and the names of other projects. Pure, so every kind of private thing is a line in a test.
///
/// It is the second fence, not the first. A source with a known shape is cut down to a list of
/// fields before it gets here (`BugReportShape`), because a pattern only finds what someone
/// thought of. This catches what is inside the text those fields hold.
struct BugReportRedactor: Sendable {
    struct Project: Sendable, Equatable {
        var path: String
        /// `project-2`. The report's own project is `project-1` when it has one.
        var label: String
        /// The one the report is about. Its name stays in the text (its plan is full of it); its
        /// path does not, because the folders above a project are often clients' names.
        var isSubject = false
        /// What its task ids start with, which need not be the folder's name.
        var taskPrefixes: Set<String> = []
        /// The folder's name is a word of the language. On its own it names nobody's project, and
        /// replacing it rewrites sentences. Its path and its task ids are still replaced.
        var nameIsOrdinary = false
    }

    struct Identity: Sendable, Equatable {
        var home: String
        var login: String
        var fullName: String
        var machineNames: [String] = []
        /// What the user calls each paired host, with its label.
        var hosts: [String: String] = [:]
        var projects: [Project] = []
        var accounts: [Account] = []
    }

    /// One login of one agent. People name these for whoever pays (`Acme`), so the report has
    /// `account-1` for the name and for the id alike.
    struct Account: Sendable, Equatable {
        var id: String
        var label: String
        /// The name the user gave it, and its organization's.
        var names: [String] = []
        /// The names that are also words of the language, replaced only as written: a login called
        /// `Target` must not cost the report every "target".
        var ordinaryNames: Set<String> = []
    }

    let identity: Identity
    private let replacements: [Replacement]
    private let sensitiveKey: NSRegularExpression

    init(_ identity: Identity) {
        self.identity = identity
        replacements = Self.replacements(identity)
        sensitiveKey = Self.regex(#"(?i)(password|passwd|secret|credential|private_?key|api_?key|cookie|authorization|email|^token$|(access|refresh|auth|id|session)_?token$)"#)
    }

    // MARK: Files

    /// `.json` and `.jsonl` are redacted value by value and written again, because a pattern run
    /// over JSON text eats quotes and braces (`"token": "x"}` ends at the first space) and leaves a
    /// file nobody can parse. A line that does not parse is dropped: it is the half of a record the
    /// app was still writing.
    func file(_ data: Data, named name: String) -> Data {
        if name.hasSuffix(".jsonl") {
            var out = Data()
            for line in data.split(separator: 0x0A) {
                guard let value = try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed) else { continue }
                out.append(Self.encode(json(value), pretty: false))
                out.append(0x0A)
            }
            return out
        }
        if name.hasSuffix(".json"), let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) {
            return Self.encode(json(value), pretty: true)
        }
        return Data(text(String(decoding: data, as: UTF8.self)).utf8)
    }

    static func encode(_ value: Any, pretty: Bool) -> Data {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        return (try? JSONSerialization.data(withJSONObject: value, options: pretty ? options.union(.prettyPrinted) : options)) ?? Data()
    }

    func json(_ value: Any) -> Any {
        switch value {
        case let string as String: return text(string)
        case let list as [Any]: return list.map(json)
        case let object as [String: Any]:
            var out: [String: Any] = [:]
            for (key, value) in object {
                if ["env", "environment"].contains(key.lowercased()), let variables = value as? [String: Any] {
                    out[key] = variables.keys.sorted()
                } else if value is String, matches(sensitiveKey, key) {
                    out[key] = "[redacted]"
                } else {
                    out[text(key)] = json(value)
                }
            }
            return out
        default: return value
        }
    }

    // MARK: Text

    func text(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        // JSON inside a string escapes its slashes, which would hide every path and URL in it.
        var text = raw.contains("\\/") ? raw.replacingOccurrences(of: "\\/", with: "/") : raw
        for step in replacements { text = step.apply(text) }
        return text
    }

    private struct Replacement: Sendable {
        let apply: @Sendable (String) -> String
        init(_ apply: @escaping @Sendable (String) -> String) { self.apply = apply }
        init(_ pattern: String, _ template: String) {
            let regex = BugReportRedactor.regex(pattern)
            apply = { text in
                regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
            }
        }
        init(_ pattern: String, _ replace: @escaping @Sendable (_ groups: [String]) -> String) {
            let regex = BugReportRedactor.regex(pattern)
            apply = { text in
                let source = text as NSString
                let found = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
                guard !found.isEmpty else { return text }
                var out = "", at = 0
                for match in found {
                    out += source.substring(with: NSRange(location: at, length: match.range.location - at))
                    out += replace((0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0)) })
                    at = match.range.location + match.range.length
                }
                return out + source.substring(from: at)
            }
        }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    private func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    private static func quote(_ text: String) -> String { NSRegularExpression.escapedPattern(for: text) }
    /// A name on its own, not inside a longer word.
    private static func word(_ name: String) -> String { "(?<![A-Za-z0-9])\(quote(name))(?![A-Za-z0-9])" }

    /// The order matters: keys before URLs (a key may hold a slash), URLs before addresses, whole
    /// project paths before the home folder they are in, paths before the names inside them.
    private static func replacements(_ who: Identity) -> [Replacement] {
        var steps: [Replacement] = [
            // To the end when the END line was cut off by a length cap.
            Replacement(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#, "[redacted key]"),
            Replacement(#"(?i)\b([a-z][a-z0-9+.-]*)://([^\s"'<>\\)\]]+)"#, { groups in url(scheme: groups[1], rest: groups[2]) }),
            Replacement(#"(?<![\w.-])[\w.-]+@[\w.-]+:[\w./~-]*[A-Za-z][\w./~-]*"#, "<git-remote>"),
            Replacement(#"(?<![A-Za-z0-9_])([A-Z][A-Z0-9_]{2,})=(?:"[^"]*"|'[^']*'|[^\s,;)}\]]+)"#, "$1=[removed]"),
            Replacement(#"(?i)(\b(?:Basic|Digest)\s+)[A-Za-z0-9+/=]{8,}"#, "$1[redacted]"),
            Replacement(SecretRedaction.redact),
            Replacement(#"(?<![A-Za-z0-9])(?:xox[abeoprs]-[A-Za-z0-9-]{10,}|AIza[A-Za-z0-9_-]{30,}|ASIA[0-9A-Z]{16}|glpat-[A-Za-z0-9_-]{16,}|github_pat_[A-Za-z0-9_]{20,}|npm_[A-Za-z0-9]{30,}|xai-[A-Za-z0-9]{20,}|ya29\.[A-Za-z0-9_-]{20,}|(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,})"#, "[redacted]"),
            Replacement(#"(?i)((?:credential|cookie|private[_-]?key)s?["']?\s*[=:]\s*)(?!\[red)\S+"#, "$1[redacted]"),
            Replacement(#"(?i)[a-z0-9._+-]+(?:@|%40)[a-z0-9-]+(?:\.[a-z0-9-]+)+"#, "<email>"),
            // A login whose domain was left out, as `tailscale status` prints it.
            Replacement(#"(?i)(?<![\w@/.-])[a-z0-9][a-z0-9._+-]*@(?=\s|$)"#, "<email>"),
        ]

        // Accounts, by id in every file at once, so a label means one login throughout the report.
        let accounts = Dictionary(who.accounts.map { ($0.id.lowercased(), $0.label) }) { first, _ in first }
        if !accounts.isEmpty {
            steps.append(Replacement("(?i)(?<![A-Za-z0-9])(?:\(accounts.keys.sorted().map(quote).joined(separator: "|")))(?![A-Za-z0-9])", { groups in accounts[groups[0].lowercased()] ?? groups[0] }))
        }
        let named = who.accounts.flatMap { account in account.names.map { (name: $0, account: account) } }
        for (name, account) in named.sorted(by: { $0.name.count > $1.name.count }) where name.count > 1 && !commonWords.contains(name.lowercased()) {
            let isOrdinary = name.count < 5 || account.ordinaryNames.contains(name)
            guard !isOrdinary || name.contains(where: \.isUppercase) else { continue }
            steps.append(Replacement((isOrdinary ? "" : "(?i)") + word(name), { _ in account.label }))
        }

        // Paths. Claude files a project's conversations under its path with every other character a
        // dash, so the folder name alone spells the whole path out.
        steps.append(Replacement(#"(?<![A-Za-z0-9])-(?:Users|home|Volumes)-[A-Za-z0-9-]+"#, "<project-folder>"))
        for project in who.projects.sorted(by: { $0.path.count > $1.path.count }) where project.path.count > 1 {
            let rest = project.isSubject ? #"()"# : #"((?:/(?:[^/~\n"'<>|:]{1,60}/)*[^/\s"'<>|:,;)\]}\\]*)?)"#
            steps.append(Replacement("(?i)\(quote(project.path))(?![A-Za-z0-9_-])\(rest)", { groups in
                project.label + (groups[1].count > 1 ? "/" + masked(groups[1]) : groups[1])
            }))
        }
        if who.home.count > 1 { steps.append(Replacement("(?i)\(quote(who.home))(?![A-Za-z0-9_.-])", "~")) }
        steps += [
            Replacement(#"/(?:Users|home)/[^/\s"'<>|:,;)\]}\\]+"#, "~"),
            Replacement(#"~(/(?:[^/~\n"'<>|:]{1,60}/)*[^/\s"'<>|:,;)\]}\\]*)"#, { groups in "~" + home(groups[1]) }),
            Replacement(#"/Volumes(/(?:[^/~\n"'<>|:]{1,60}/)*[^/\s"'<>|:,;)\]}\\]*)"#, { groups in "<volume>/" + masked(groups[1]) }),
        ]

        // Machines.
        for name in who.machineNames.sorted(by: { $0.count > $1.count }) where !name.isEmpty {
            // Short names keep their case: a Mac called "m5" must not rename an M5 chip.
            steps.append(Replacement("\(name.count < 4 ? "" : "(?i)")\(word(name))(?:\\.(?:local|lan|home|internal))?", "<this-mac>"))
        }
        for (name, label) in who.hosts.sorted(by: { $0.key.count > $1.key.count }) where name.count > 1 {
            steps.append(Replacement("\(name.count < 4 ? "" : "(?i)")\(word(name))(?:\\.(?:local|lan|home|internal))?", { _ in label }))
        }
        steps += [
            Replacement("(?i)(?<![A-Za-z0-9])(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\\.)+(?:(?:vercel|netlify|web)\\.app|\(domainEndings))(?![A-Za-z0-9_-]|\\.[A-Za-z])",
                        { groups in isPublic(groups[0]) ? groups[0] : "<host>" }),
            Replacement(#"(?<![A-Za-z0-9])ip(?:-\d{1,3}){4}(?![0-9])"#, "<host>"),
            Replacement(#"(?i)(?<![0-9a-f:])(?:[0-9a-f]{2}:){5}[0-9a-f]{2}(?![0-9a-f:])"#, "<mac-address>"),
            Replacement(#"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.]*\d)"#, { groups in
                isLoopback(groups[0]) || groups[0].split(separator: ".").contains { Int($0)! > 255 } ? groups[0] : "<ip>"
            }),
            Replacement(#"(<ip>[ \t]+)[A-Za-z0-9][A-Za-z0-9.-]*([ \t]+<(?:email|user)>)"#, "$1<host>$2"),
            // Checked with the system's own parser: a clock time and `std::vector` look alike here.
            Replacement(#"(?<![A-Za-z0-9:.])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?![A-Za-z0-9:])"#, { groups in
                var address = in6_addr()
                return groups[0].contains { $0 != ":" && $0 != "1" } && inet_pton(AF_INET6, groups[0], &address) == 1 ? "<ip>" : groups[0]
            }),
        ]

        // People, then other projects by name.
        let names = who.fullName.split(whereSeparator: { !$0.isLetter }).map(String.init)
        if let first = names.first, let last = names.last, names.count > 1 {
            let middle = names.map(quote).joined(separator: "[\\s._-]*")
            steps.append(Replacement("(?i)(?<![A-Za-z0-9])(?:\(middle)|\(quote(last))[\\s.,_-]*\(quote(first))|\(quote(String(first.prefix(1))))\(quote(last)))(?![A-Za-z0-9])", "<user>"))
        }
        // A short name only as it is written, so a person called Will does not cost the report every
        // "will"; a longer one in any case, for the relatives who share it.
        for name in names where name.count > 2 { steps.append(Replacement((name.count > 4 ? "(?i)" : "") + word(name), "<user>")) }
        if who.login.count > 2, !commonWords.contains(who.login.lowercased()) {
            steps.append(Replacement("(?i)\(word(who.login))", "<user>"))
        }
        for project in who.projects where !project.isSubject {
            let name = (project.path as NSString).lastPathComponent
            for prefix in project.taskPrefixes.union([name]).sorted(by: { $0.count > $1.count }) where !prefix.isEmpty {
                steps.append(Replacement("(?i)(?<![A-Za-z0-9])\(quote(prefix))-(?=[a-z0-9]{2,6}(?:\\.[0-9]+)*(?![A-Za-z0-9-]))", { _ in project.label + "-" }))
            }
            guard name.count > 3, !project.nameIsOrdinary, !commonWords.contains(name.lowercased()) else { continue }
            // Inside a longer word too, once the name is long enough not to be an ordinary one:
            // `OstranderKit` names the client as well as `ostrander` does.
            steps.append(Replacement("(?i)" + (name.count > 6 ? quote(name) : word(name)), { _ in project.label }))
        }
        return steps
    }

    /// Folder and account names that are also this app's own words. Their paths are still replaced;
    /// the bare word is not, or a project called `claude` would rename every agent in the report.
    private static let commonWords: Set<String> = [
        "claude", "codex", "gemini", "grok", "opencode", "agent", "agents", "canvas", "cloud", "config", "core", "docs", "flight-deck",
        "flightdeck", "fleet", "host", "hosts", "intake", "main", "master", "mobile", "phone", "planning", "plugin", "plugins", "project",
        "projects", "release", "runner", "scripts", "server", "session", "sessions", "shell", "source", "state", "status", "swarm",
        "task", "tasks", "terminal", "test", "tests", "tools", "user", "users", "admin", "guest", "root", "work", "working", "waiting", "idle", "busy",
        "personal", "private", "home", "default", "business", "team", "company", "client", "backup", "spare", "second", "local", "other",
    ]

    /// What a host name ends in. A list, because `SessionStore.swift` and `ops.count` have the same
    /// form; endings that are also file types or common in code (`sh`, `md`, `rs`, `app`, `name`,
    /// `info`, `run`) are left out, and a host seen in a URL is replaced whatever it ends in.
    private static let domainEndings = """
        com|net|org|io|ai|co|cloud|local|lan|internal|corp|dev|gov|edu|mil|int|tech|example|school|church|academy|university|college|agency|studio|\
        design|digital|online|site|website|store|shop|space|world|global|team|group|company|business|consulting|services|solutions|systems|\
        software|technology|engineering|network|media|news|blog|live|life|health|care|clinic|dental|law|legal|finance|bank|capital|fund|money|\
        energy|farm|house|homes|realty|estate|travel|restaurant|cafe|coffee|fitness|foundation|community|family|org\\.uk|co\\.uk|biz|xyz|\
        us|uk|eu|ca|de|fr|nl|ch|es|se|dk|ie|au|nz|jp|kr|cn|br|mx|za|tv|fm|gg|vc
        """

    // MARK: Paths

    /// `/src/billing/tax.ts` → `<path>.ts`: which file it was is the user's business, what kind of
    /// file is a fact about the bug.
    private static func masked(_ path: String) -> String {
        guard path != "/", !path.isEmpty else { return "" }
        let suffix = (path as NSString).pathExtension
        return "<path>" + (suffix.isEmpty || suffix.count > 8 || !suffix.allSatisfy { $0.isLetter || $0.isNumber } ? "" : ".\(suffix)")
    }

    /// A path under the home folder: kept where the app and the agents keep their own files, masked
    /// everywhere else, since the folders people make are named for what they work on.
    private static func home(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = parts.first else { return path }
        let agents: Set<Substring> = [".claude", ".codex", ".gemini", ".grok", ".config", ".local"]
        if agents.contains(first) { return path }
        if first == "Library", parts.count > 2, ["Logs", "Caches"].contains(parts[1]) || parts[1] == "AppSupport" || (parts[1] == "Application Support" && parts[2].hasPrefix("Flight Deck")) { return path }
        return "/" + masked(path)
    }

    // MARK: URLs

    /// Hosts that say nothing about the user: the services the agents and the app itself call.
    private static let publicHosts = ["anthropic.com", "claude.ai", "openai.com", "chatgpt.com", "googleapis.com", "x.ai", "apple.com",
                                      "github.com", "githubusercontent.com", "flightdeckapp.dev"]
    private static func isPublic(_ host: String) -> Bool {
        publicHosts.contains { host.lowercased() == $0 || host.lowercased().hasSuffix(".\($0)") }
    }
    private static func isLoopback(_ host: String) -> Bool { host == "localhost" || host.hasPrefix("127.") || host == "0.0.0.0" }

    /// Never a login, a query or a fragment: that is where tokens ride. A path only where it names
    /// an API's endpoint; on GitHub it names a repository.
    private static func url(scheme: String, rest: String) -> String {
        guard scheme.lowercased() != "file" else { return rest }
        let authority = rest.prefix { !"/?#".contains($0) }
        let path = rest.dropFirst(authority.count).prefix { !"?#".contains($0) }
        let address = authority.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let host = address.hasPrefix("[") ? address : String(address.prefix { $0 != ":" })
        if isLoopback(host) { return "\(scheme)://\(address)\(path)" }
        let isAPI = isPublic(host) && !host.lowercased().contains("github")
        return "\(scheme)://\(isPublic(host) ? address : "<host>")" + (path.isEmpty ? "" : isAPI ? String(path) : "/…")
    }
}

extension BugReportRedactor.Identity {
    /// Who and what this Mac is. `gethostname`, never `ProcessInfo.hostName` or `Host`: those look
    /// the name up over the network, and collecting a report makes no network call.
    static func thisMac() -> Self {
        var buffer = [CChar](repeating: 0, count: 256)
        let kernel = gethostname(&buffer, buffer.count - 1) == 0 ? String(cString: buffer) : ""
        let local = SCDynamicStoreCopyLocalHostName(nil) as String?
        let computer = SCDynamicStoreCopyComputerName(nil, nil) as String?
        let names = [kernel, String(kernel.prefix { $0 != "." }), local, computer].compactMap { $0 }
        return Self(home: NSHomeDirectory(), login: NSUserName(), fullName: NSFullUserName(),
                    machineNames: Array(Set(names.filter { $0.count > 1 && $0 != "localhost" })))
    }
}
