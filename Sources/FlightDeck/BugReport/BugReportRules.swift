import Foundation

/// The patterns `BugReportRedactor` runs over one line of text: first those for secrets, then
/// places, then the names this Mac knows.
struct BugReportRules: Sendable {
    /// One pattern and what takes its place. What an earlier rule wrote stands between the
    /// vocabulary's two marks, and no later rule looks inside.
    struct Rule: Sendable {
        let apply: @Sendable (String, BugReportRedactor) -> String
        /// It looks for names, and for nothing else.
        var isName = false

        /// `needs` are characters, and `mentions` a quick pattern, without which there can be no match:
        /// most lines hold nothing private, and they are most of the work.
        init(_ pattern: String, needs: String? = nil, mentions: NSRegularExpression? = nil, _ replace: @escaping @Sendable (_ groups: [String], _ redactor: BugReportRedactor) -> String) {
            let regex = try! NSRegularExpression(pattern: #"\uE000[^\uE000\uE001]*\uE001|(?:\#(pattern))"#)
            apply = { text, redactor in
                if let needs, !text.utf8.contains(where: needs.utf8.contains) { return text }
                if let mentions, mentions.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil { return text }
                let source = text as NSString
                let found = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
                guard !found.isEmpty else { return text }
                var out = "", at = 0
                for match in found {
                    out += source.substring(with: NSRange(location: at, length: match.range.location - at))
                    let groups = (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0)) }
                    out += groups[0].hasPrefix(BugReportVocabulary.open) ? groups[0] : replace(groups, redactor)
                    at = match.range.location + match.range.length
                }
                return out + source.substring(from: at)
            }
        }
        /// Keeps the first group, which is the name of what goes.
        init(_ pattern: String, needs: String? = nil, _ placeholder: String, keepingFirst: Bool = false) {
            self.init(pattern, needs: needs) { groups, _ in (keepingFirst ? groups[1] : "") + BugReportRules.keep(placeholder) }
        }
        init(_ apply: @escaping @Sendable (String, BugReportRedactor) -> String) { self.apply = apply }
    }

    static func keep(_ text: String) -> String { BugReportVocabulary.open + text + BugReportVocabulary.close }

    private let before: [Rule], after: [Rule], named: [Rule], isClosed: Bool
    private let vocabulary: BugReportVocabulary

    /// The order matters: URLs before credentials (a query ends where the URL does, a value at the end
    /// of the line), both before addresses, whole paths before the names inside them.
    init(_ who: BugReportRedactor.Identity, _ named: BugReportNames, _ vocabulary: BugReportVocabulary, closed: Bool) {
        isClosed = closed
        self.vocabulary = vocabulary
        before = (closed ? [Self.assignedID] : []) + [Self.windows, Self.url(vocabulary)] + Self.credentials(closed: closed)
        let roots = try! NSRegularExpression(pattern: Self.rootPattern(who, closed: closed))
        var rules: [Rule] = [
            // Encoded data, and any line of a private key whose first and last lines are elsewhere.
            Rule(#"(?<![A-Za-z0-9+/])[A-Za-z0-9+/]{60,}+={0,2}"#) { groups, _ in
                let run = groups[0]
                return run.contains(where: \.isNumber) && run.contains(where: \.isLowercase) && run.contains(where: \.isUppercase) ? Self.keep("[redacted]") : run
            },
            Rule(#"(?i)(?<![\w.@-])(?:www\.)?((?:gist\.|raw\.|api\.)?(?:github|githubusercontent|gitlab|bitbucket|codeberg|sourcehut)\.(?:com|org))/[^\s"'<>)\]]+"#, needs: "/") { groups, _ in Self.keep(groups[1].lowercased() + "/…") },
            // `gh` takes a repository by its owner and name alone.
            Rule(#"(?i)(\bgh\s[^\n\uE000\uE001]{0,80}?\s|(?<![\w-])(?:-R|--repo)[= ]\s?)(?!-)[\w.-]{1,100}/[\w.-]{1,100}"#, needs: "/", "<repository>", keepingFirst: true),
            Rule(#"(?<![\w.-])[\w.-]{1,200}@[\w.-]{1,200}:(?!\d+\b)[\w./~-]{1,400}"#, needs: "@", "<git-remote>"),
            Rule(#"(?<![\w./-])[\w-]{1,100}(?:\.[\w-]{1,100}){0,8}:(?!//)[\w./~-]{1,400}?\.git\b"#, needs: ":", "<git-remote>"),
            Rule { text, _ in Self.outside(text) { SecretRedaction.redact($0).replacingOccurrences(of: "[redacted]", with: Self.keep("[redacted]")) } },
            // The rest of a key that a colour had cut in two.
            Rule { text, _ in
                guard text.contains(BugReportVocabulary.edge) else { return text }
                return text.replacingOccurrences(of: #"(\uE000\[redacted\]\uE001)(?:\uE004+[A-Za-z0-9_+/=-]+)+"#, with: "$1", options: .regularExpression)
            },
            Rule(#"(?i)\barn:[a-z0-9-]*:[^\s"'<>,;)\]}]+"#, needs: ":", "<arn>"),
            Rule(#"(?i)(?<![a-z0-9._+-])[a-z0-9._+-]{1,200}@[a-z0-9-]{1,100}(?:\.[a-z0-9-]{1,100}){1,8}"#, needs: "@", "<email>"),
            // A login whose domain was left out, as `tailscale status` prints it.
            Rule(#"(?i)(?<![\w@/.-])[a-z0-9][a-z0-9._+-]{0,200}@(?=\s|$)"#, needs: "@", "<email>"),
        ]
        if !closed, !who.accounts.isEmpty {
            rules.append(Rule("(?i)(?<![A-Za-z0-9])(?:\(who.accounts.map { NSRegularExpression.escapedPattern(for: $0.id) }.joined(separator: "|")))(?![A-Za-z0-9])") { groups, redactor in Self.keep(redactor.account(groups[0])) })
        }
        // A task's id starts with its project's name, or with what its tracker was told to use.
        let prefixes = Set(who.projects.filter { closed || !$0.isSubject }.flatMap { project in
            project.taskPrefixes.union([(project.path as NSString).lastPathComponent].filter { !BugReportVocabulary.ownNames.contains(BugReportNames.fold($0)) })
        }).sorted { ($0.count, $0) > ($1.count, $1) }
        if !prefixes.isEmpty {
            rules.append(Rule("(?i)(?<![\\p{L}\\p{N}_-])(?:\(prefixes.map(NSRegularExpression.escapedPattern).joined(separator: "|")))-[a-z0-9]{1,6}(?:\\.\\d{1,3})*(?![\\p{L}\\p{N}_]|-[\\p{L}\\p{N}]|\\.json)", needs: "-") { groups, redactor in
                let task = redactor.task(groups[0])
                // `flight-deck-debug` is a folder of the app's, and no task.
                return task.hasPrefix("id-") && vocabulary.survives(groups[0]) ? groups[0] : Self.keep(task)
            })
        }
        rules += [
            Rule { text, redactor in redactor.paths(in: text, roots, isClosed: closed) },
        ]
        if closed { rules += [Self.id, Self.shortID] }
        rules += [
            // Claude files a project's conversations under its path with every other character a dash.
            Rule(#"(?<![A-Za-z0-9])-(?:Users|home|Volumes)-[A-Za-z0-9-]+"#, needs: "-", "<project-folder>"),
            Rule(#"(?i)(\bprojects/)[a-z][a-z0-9-]{4,28}[a-z0-9]\b"#, needs: "/", "<cloud-project>", keepingFirst: true),
            Rule(#"(?i)((?:--project[= ]+|\bproject_?id["']?\s*[:=]\s*["']?|\bconfig set project )["']?)[a-z][\w:.-]*"#, "<cloud-project>", keepingFirst: true),
            Rule(#"(?i)(\b(?:in|for|of|to|from) project\s+["'`]?)(?!project-\d)(?=[a-z0-9-]*[-\d])[a-z][a-z0-9-]{4,28}[a-z0-9]\b"#, "<cloud-project>", keepingFirst: true),
            Rule(#"(?<![\w-])[a-z][a-z0-9]{0,40}(?:-[a-z0-9]{1,40}){0,12}-\d{5,6}(?![\w-])"#, needs: "-", "<cloud-project>"),
            Rule(#"(?<![\w.])(?:\d{12}|\d{4}-\d{4}-\d{4})(?![\w.-])"#, "<cloud-account>"),
            Rule(#"(?<!\d)\d{3,4}(?:[ -]\d{3,4}){2,4}(?!\d)"#, "<number>"),
        ]
        after = rules
        let names = named.rules(closed: closed)
        self.named = (closed ? [Self.ownFile] : []) + names.whole + [
            // Between the names of several words and those of one: a pool called `claude-max` is no model, and
            // in a model's name, or as an effort, `max` is nobody called Max.
            Rule("(?i)(?<![\\p{L}\\p{N}_./-])\(BugReportVocabulary.model)(?![\\p{L}\\p{N}_]|[-.][\\p{L}\\p{N}])", needs: "-") { groups, _ in Self.keep(groups[0]) },
            Rule(#"(?i)(effort["']?\s*[=:]\s*["']?)(minimal|low|medium|high|xhigh|max|ultra|none)\b"#) { groups, _ in groups[1] + Self.keep(groups[2]) },
        ] + names.single + Self.addresses(vocabulary)
    }

    /// `line` redacted, or nil when time ran out on the way.
    func apply(_ line: String, _ redactor: BugReportRedactor, isLate: () -> Bool = { false }) -> String? {
        guard line.contains(BugReportVocabulary.edge) else { return once(line, redactor, isLate) }
        // A terminal's code stood here. It can be the edge of a key (`[32mghp_…`) or be in the middle of one
        // that `grep` coloured, and nothing tells which: so once with the edge there, and once without.
        guard let first = once(line, redactor, isLate) else { return nil }
        return once(first.replacingOccurrences(of: BugReportVocabulary.edge, with: ""), redactor, isLate)
    }

    private func once(_ line: String, _ redactor: BugReportRedactor, _ isLate: () -> Bool) -> String? {
        func run(_ rules: [Rule], _ text: String) -> String? {
            var text = text
            for rule in rules {
                if isLate() { return nil }
                text = rule.apply(text, redactor)
            }
            return text
        }
        /// The places, then the app's sentences while their words are still there, then the names in both.
        func rest(_ text: String) -> String? {
            guard let placed = run(after, text) else { return nil }
            return run(named, isClosed && !placed.contains(BugReportVocabulary.edge) ? vocabulary.marked(placed) : placed)
        }
        guard let first = run(before, line) else { return nil }
        let decoded = Self.decoded(first, redactor)
        if decoded == first { return rest(first) }
        guard let again = run(before, redactor.nested(decoded, isClosed: isClosed)), let out = rest(again) else { return nil }
        // Nothing was hidden behind an escape, so a plan's `"\n"` stays as it was written.
        return !isClosed && out == Self.decoded(line, redactor) ? line : out
    }

    /// Whether a name of this Mac is in `text`.
    func hasNames(_ text: String, _ redactor: BugReportRedactor) -> Bool { named.contains { $0.isName && $0.apply(text, redactor) != text } }

    /// `body` for the text between what earlier rules wrote.
    private static func outside(_ text: String, _ body: (String) -> String) -> String {
        guard text.contains(BugReportVocabulary.open) else { return body(text) }
        return text.components(separatedBy: BugReportVocabulary.open).enumerated().map { index, part in
            guard index > 0, let end = part.range(of: BugReportVocabulary.close) else { return body(part) }
            return BugReportVocabulary.open + part[..<end.upperBound] + body(String(part[end.upperBound...]))
        }.joined()
    }

    // MARK: Escapes

    /// Before anything is taken for an escape: the `\n` of `C:\new` is none.
    private static let windows = Rule(#"(?:(?<![A-Za-z0-9])|(?<=\\[nrt]))[A-Za-z]:(?:\\+|/(?!/))[^\n"<>|\uE000\uE001]{0,1000}"#, needs: ":") { groups, _ in
        let name = groups[0].split(whereSeparator: { "\\/".contains($0) }).last.map(String.init) ?? "", ending = (name as NSString).pathExtension.split(separator: " ").first?.lowercased() ?? ""
        return keep("<path>" + (BugReportVocabulary.extensions.contains(ending) ? ".\(ending)" : ""))
    }
    private static let escape = Rule(#"\\{1,16}(?:u([0-9A-Fa-f]{4})|([nrt])|(["'/]))|((?:%[0-9A-Fa-f]{2})+)"#) { groups, _ in
        if !groups[1].isEmpty { return UInt32(groups[1], radix: 16).flatMap(Unicode.Scalar.init).map { unmarked(String(Character($0))) } ?? "?" }
        if !groups[2].isEmpty { return groups[2] == "t" ? "\t" : "\n" }
        return groups[3].isEmpty ? groups[4].removingPercentEncoding.map(unmarked) ?? "?" : groups[3]
    }
    /// A mark written out (`\ue000`) would be taken for one of this file's own, and what it stands around
    /// for redacted.
    private static func unmarked(_ decoded: String) -> String { String(String.UnicodeScalarView(decoded.unicodeScalars.filter { !(0xE000...0xF8FF).contains($0.value) })) }

    /// JSON in a string writes a newline as `\n` and a slash as `\/`, and a URL a slash as `%2F`. To a
    /// pattern the `n` is a letter before the key that follows, which hid every key at the start of a
    /// line.
    private static func decoded(_ text: String, _ redactor: BugReportRedactor) -> String {
        guard text.utf8.contains(where: { $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "%") }) else { return text }
        var text = text
        // Text quoted in text quoted in text: each pass takes one layer off, and shortens it.
        for _ in 0..<8 {
            let next = escape.apply(text, redactor)
            if next == text { break }
            text = BugReportRedactor.plain(next, keepingMarks: true)
        }
        return text
    }

    // MARK: Secrets

    private static let word = #"pass(?:word|wd|phrase|code)?|pwd|secret|token|credentials?|cookie|api[_-]?key|private[_-]?key|access[_-]?key"#
    private static let credential = try! NSRegularExpression(pattern: "(?i)pass|pwd|secret|token|credential|cookie|key|auth|pat")
    private static let camel = "Password|Passphrase|Passcode|Secret|Token|Credentials?|Cookie|A(?:pi|PI)Key|PrivateKey|AccessKey"
    /// To the closing quote, or to the end of the line or the next `name=` or `--flag`: a passphrase
    /// has spaces.
    private static let value = #"("(?:\\.|[^"\\\n]|"(?![\s,;}\])]|$))*+"?|'(?:\\.|[^'\\\n]|'(?![\s,;}\])]|$))*+'?|[^\n]*?(?=\s[\w.-]{1,64}=|\s--?[A-Za-z]|["'][\s,;}\])]|\n|$))"#

    private static func credentials(closed: Bool) -> [Rule] {
        // A phone message's token is its id, the thread that ties the lines about a lost one together.
        let done = closed ? #"(?!\uE000(?:\[re|id-|[0-9A-Fa-f]{8}-))"# : #"(?!\uE000\[re)"#
        let assigned: @Sendable ([String], BugReportRedactor) -> String = { groups, _ in groups[2].isEmpty ? groups[0] : groups[1] + keep("[redacted]") }
        return [
            Rule(#"(?i)((?<![\w-])--?(?:password|passwd|pass|passphrase|token|secret|api-key|access-key|auth-token|credentials?|pat)(?:=|\s+))\#(done)("(?:\\.|[^"\\\n])*"?|'[^'\n]*'?|\S+)"#, needs: "-", mentions: credential, assigned),
            Rule(#"((?<![\w-])(?:-u|--user|--proxy-user)(?:=|\s*)["']?)[^\s:"'=]+:[^\s"']+"#, needs: "-", "[redacted]", keepingFirst: true),
            Rule(#"(?i)(\bmachine\s+)\S+\s+login\s+\S+(?:\s+(?:password|account)\s+\S+)*"#, "[redacted]", keepingFirst: true),
            Rule(#"(?i)(\blogin\s+)\S+\s+password\s+\S+"#, "[redacted]", keepingFirst: true),
            Rule(#"(?i)(^\s*password\s+)\S+\s*$"#, "[redacted]", keepingFirst: true),
            Rule(#"(?i)(authorization["']?\s*[:=]\s*["']?(?:(?:Basic|Digest|Bearer|Token)\s+)?)(?!\uE000\[re)[^\s"']+"#, "[redacted]", keepingFirst: true),
            Rule(#"(?i)(\b(?:Basic|Digest)\s+)(?=[A-Za-z+/=]{0,200}\d|[a-z+/=]{0,200}[A-Z])[A-Za-z0-9+/=]{8,}"#, "[redacted]", keepingFirst: true),
            Rule(#"(?i)((?<![A-Za-z])(?:[\w-]{0,60}[_-])?(?:\#(word))["']?\s*[=:]\s*)\#(done)\#(value)"#, needs: "=:", mentions: credential, assigned),
            Rule(#"((?<![A-Za-z0-9_])[a-z]\w{0,60}?(?:\#(camel))["']?\s*[=:]\s*)\#(done)\#(value)"#, needs: "=:", mentions: credential, assigned),
            Rule(#"(?<![A-Za-z0-9_])([A-Z][A-Z0-9_]{2,80}=)(?!\uE000\[re)(?:"[^"\n]*"?|'[^'\n]*'?|[^\s,;)}\]]+)"#, needs: "=", "[removed]", keepingFirst: true),
        ]
    }

    /// The report's list of its own files. `app` is a common name for a project, and made
    /// `project-2-log.jsonl` of the log.
    private static let ownFile = Rule("(?<![\\w./-])(?:\((BugReportShape.files.keys.sorted() + ["intake-plan.md", "transcript.jsonl"]).map(NSRegularExpression.escapedPattern).joined(separator: "|")))(?![\\w/-])") { groups, _ in keep(groups[0]) }
    private static let uuid = #"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}(?![0-9A-Fa-f-])"#
    /// After the paths, which have ids in them.
    private static let id = Rule(#"(?<![0-9A-Fa-f-])\#(uuid)"#, needs: "-") { groups, redactor in keep(redactor.uuid(groups[0])) }
    /// The short ids of runs, turns and commits, and the agents' ids of their calls. Nobody wrote
    /// these, but a log with two turns at once is of no use when both are `<word>`.
    private static let shortID = Rule(#"(?<![\p{L}\p{N}_./-])(?:(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{6,40}|[0-9a-f]{8}(?:-[0-9a-f]{3,4}){1,3}|(?:toolu|call|msg|req|resp|ses|prt|rs|fc)_[A-Za-z0-9_]{6,80})(?![\p{L}\p{N}_]|[./-][\p{L}\p{N}])"#) { groups, redactor in keep(redactor.reference(groups[0])) }
    /// Before the credentials, which `token=` would make of one.
    private static let assignedID = Rule(#"([=:]\s?["']?)(\#(uuid)|id-[0-9a-f]{6}\b)"#, needs: "-") { groups, redactor in groups[1] + keep(groups[2].hasPrefix("id-") ? groups[2] : redactor.uuid(groups[2])) }

    // MARK: Places

    static let roots: Set<String> = ["Volumes", "opt", "srv", "private", "tmp", "var", "workspace", "workspaces", "root", "mnt", "media", "data", "etc", "nix"]

    private static func rootPattern(_ who: BugReportRedactor.Identity, closed: Bool) -> String {
        let own = who.projects.map(\.path) + [who.home]
        let names = roots.union(["Users", "home"]).union(own.compactMap { $0.split(separator: "/").first.map(String.init) })
        let root = closed ? #"(?=/[\p{L}\p{N}._@+…-])"# : "(?=/(?:\(names.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|")))(?![\\p{L}\\p{N}_-]))"
        return #"\uE000[^\uE000\uE001]*\uE001|(?<![\p{L}\p{N}_.~/…$\uE001-])(?:\$\{?HOME\}?(?=/)|~[\w.-]*(?=/)|~(?![\w~=/.-])|\#(root))|(?<=[\s"'=]-[A-Za-z])\#(root)"#
    }

    /// Hosts that say nothing about the user: the services the agents and the app itself call.
    private static let publicHosts = ["anthropic.com", "claude.ai", "openai.com", "chatgpt.com", "googleapis.com", "x.ai", "apple.com",
                                      "github.com", "githubusercontent.com", "flightdeckapp.dev"]
    private static func isPublic(_ host: String) -> Bool { publicHosts.contains { host.lowercased() == $0 || host.lowercased().hasSuffix(".\($0)") } }
    private static func isLoopback(_ host: String) -> Bool { host == "localhost" || host.hasPrefix("127.") || host == "0.0.0.0" }

    /// Never a login, a query or a fragment: that is where tokens ride. A path only where it names an
    /// API's endpoint, and of that only the words of the API: on GitHub it names a repository.
    private static func url(_ vocabulary: BugReportVocabulary) -> Rule {
        Rule(#"(?i)\b([a-z][a-z0-9+.-]{0,30})://([^\s"'<>\\)\]\uE000\uE001]+)"#, needs: ":") { groups, redactor in
            let scheme = groups[1].lowercased(), rest = groups[2]
            guard scheme != "file" else { return keep(redactor.place(rest.removingPercentEncoding ?? rest)) }
            let authority = rest.prefix { !"/?#".contains($0) }
            let path = rest.dropFirst(authority.count).prefix { !"?#".contains($0) }
            let address = authority.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let host = address.hasPrefix("[") ? address : String(address.prefix { $0 != ":" })
            let isOpen = isLoopback(host) || (isPublic(host) && !host.lowercased().contains("github"))
            let known = ["http", "https", "ssh", "ws", "wss", "postgres", "mysql", "redis", "mongodb", "git", "unix", "tcp"].contains(scheme) ? scheme : "<word>"
            // An address the app itself asks, whole; of any other, how deep it goes.
            let isOwn = isOpen && vocabulary.isPlace(host + path) && !redactor.hasNames(String(path))
            let shown = path.split(separator: "/").map { isOwn || $0.range(of: #"^v\d{1,2}$"#, options: .regularExpression) != nil ? String($0) : "…" }
            return keep("\(known)://\(isLoopback(host) || isPublic(host) ? address.lowercased() : "<host>")" + (path.isEmpty ? "" : isOpen ? "/" + shown.joined(separator: "/") : "/…"))
        }
    }

    /// What a host name ends in. A list, because `SessionStore.swift` and `ops.count` have the same
    /// form; endings that are common in code (`md`, `rs`, `id`, `is`, `name`, `info`, `run`) are
    /// left out, and a host seen in a URL is replaced whatever it ends in.
    private static let endings = """
        ac|academy|accountant|accountants|ad|ae|aero|af|ag|agency|al|ar|archi|art|arts|asia|associates|attorney|au|auction|audio|auto|az|ba|band|bank|bar|bb|bd|beauty|beer|berlin|best|bg|bh|bi|bike|bio|\
        biz|black|blog|blue|bo|boston|boutique|br|broker|brussels|build|builders|business|bw|bz|ca|cab|cafe|camera|camp|capital|car|cards|care|career|careers|casa|cash|cat|catering|cc|center|ceo|ch|charity|\
        chat|cheap|chicago|church|city|cl|claims|cleaning|clinic|clothing|club|cm|cn|coach|codes|coffee|college|cologne|community|company|construction|consulting|contractors|cooking|cool|coop|corp|country|\
        coupons|courses|cr|credit|cruises|cu|cw|cx|cy|cymru|cz|dance|dating|de|deals|degree|delivery|democrat|dental|dentist|design|diamonds|diet|digital|direct|discount|dk|dm|doctor|dog|download|dz|earth|ec|eco|\
        edu|education|ee|eg|email|energy|engineer|engineering|enterprises|equipment|es|estate|et|eu|events|example|exchange|expert|exposed|express|fail|faith|family|fan|farm|fashion|fi|film|finance|financial|fish|\
        fit|fitness|fj|flights|florist|flowers|fm|fo|football|foundation|fr|fun|fund|furniture|fyi|gallery|game|games|garden|ge|gent|gg|gh|gi|gift|gifts|gives|gl|glass|global|gmbh|gold|golf|gov|gr|graphics|\
        gratis|green|gripe|group|gs|gt|guide|guitars|guru|gy|hair|hamburg|haus|health|healthcare|help|hiphop|hk|hm|hn|hockey|holdings|holiday|home|homes|horse|hospital|host|hosting|house|hr|ht|hu|icu|ie|im|\
        immo|in|inc|industries|ink|institute|insure|int|internal|international|investments|io|iq|ir|irish|ist|istanbul|it|je|jetzt|jewelry|jm|jo|jobs|jp|juegos|ke|kg|kh|ki|kids|kim|kitchen|kiwi|koeln|kr|kw|\
        ky|kz|la|lan|land|law|lawyer|lb|lease|legal|lgbt|li|life|lighting|limo|link|live|lk|llc|loan|loans|local|localdomain|london|love|lt|ltd|lu|lv|ly|ma|management|market|marketing|markets|mba|mc|media|medical|\
        melbourne|memorial|menu|mg|miami|mil|mk|mn|mo|mobi|moda|moe|money|mortgage|movie|mr|mt|mu|museum|music|mv|mw|mx|mz|na|nagoya|net|network|news|ng|ngo|nhs|ni|ninja|nl|np|nrw|nu|nyc|nz|observer|om|one|\
        ong|online|org|organic|pa|page|paris|partners|parts|party|pe|pet|pf|pg|pharmacy|phd|photo|photography|photos|pics|pictures|pink|pizza|pk|place|pl|plumbing|plus|poker|porn|press|pro|productions|promo|\
        properties|property|pt|pub|pw|qa|quebec|realty|recipes|red|rehab|reisen|reise|rent|rentals|repair|report|republican|rest|restaurant|review|reviews|rich|rip|ro|rocks|rodeo|ru|rugby|rw|ryukyu|sa|saarland|sale|\
        salon|sarl|sb|sc|school|schule|science|scot|se|security|services|sex|sg|shoes|shop|shopping|show|si|singles|site|sk|ski|sl|sm|sn|soccer|social|software|solar|solutions|soy|space|sport|srl|st|stream|studio|\
        study|style|su|supplies|supply|support|surf|surgery|sv|sx|sydney|systems|sz|taipei|tattoo|tax|taxi|team|tech|technology|tel|tennis|theater|theatre|tienda|tips|tires|tj|tk|tl|tm|tn|today|tokyo|tools|top|\
        tours|town|toys|tr|trade|trading|training|travel|tt|tv|tw|tz|ua|ug|uk|university|uno|us|uy|uz|va|vacations|vc|ve|vegas|ventures|vet|vg|vi|viajes|video|villas|vin|vip|vision|vn|vodka|vote|voyage|vu|wales|\
        watch|webcam|website|wedding|wf|wiki|win|wine|work|works|world|ws|wtf|xxx|xyz|yachts|yoga|yokohama|za|zm|zone|zw|co|com|dev|ai|cloud|store|no|me|app|sh|so|to
        """
    /// With these it is a host. With any other, `view.page`, `build.sh` and `Deck.app` have the form as
    /// well, so there it is one unless what stands before is one of `codeWords`.
    private static let certain: Set<String> = ["com", "net", "org", "io", "ai", "co", "dev", "gov", "edu", "mil", "local", "lan", "internal", "corp", "cloud", "example"]

    private static let codeWords = Set("""
        action add app array assets block body bool border box build button card cell check clean column component config container content context core count data deck default delete deploy dev document
        driver edit editor element entry env error event fetch field file filter font form format frame func global graph group grid header height home image index info init input install item items key label
        launch layout length line link lint list load local log main make map match math menu message method model module mouse name nav node notify number object options order output page pane panel
        parent path phone pipeline play player point post process project prop props query queue range react record ref release render report request reset resource response result root row run
        runner scale scene screen script scroll search section select self server service session set settings setup shape show side sidebar signal size slot smoke source span start state status step
        storage store stream string style sub super swap sync system tab table tag target task team template test text theme this thread time title token tool track tree type unit update upload url user
        util utils value vector video view visual watch web width window word worker workspace wrapper xcode safari finder terminal preview
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static func addresses(_ vocabulary: BugReportVocabulary) -> [Rule] {
        [
            Rule("(?i)(?<![A-Za-z0-9]|[A-Za-z0-9][-.])(?:[a-z0-9][a-z0-9-]{0,62}+\\.){1,40}(?:(?:vercel|netlify|web|fly|herokuapp|onrender|pages|workers)\\.(?:app|dev|com)|\(endings))(?![A-Za-z0-9_-]|\\.[A-Za-z])", needs: ".") { groups, _ in
                let host = groups[0], parts = host.split(separator: ".").map(String.init)
                if isPublic(host) { return keep(host) }
                if !certain.contains(parts.last!.lowercased()), parts.dropLast().allSatisfy({ codeWords.contains($0.lowercased()) || BugReportVocabulary.ownNames.contains($0.lowercased()) }) { return host }
                return keep("<host>")
            },
            Rule(#"(?<![A-Za-z0-9])ip(?:-\d{1,3}){4}(?![0-9])"#, needs: "-", "<host>"),
            Rule(#"(?i)(?<![0-9a-f:])(?:[0-9a-f]{2}:){5}[0-9a-f]{2}(?![0-9a-f:])"#, needs: ":", "<mac-address>"),
            Rule(#"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.]*\d)"#, needs: ".") { groups, _ in
                isLoopback(groups[0]) || groups[0].split(separator: ".").contains { Int($0)! > 255 } ? groups[0] : keep("<ip>")
            },
            // Checked with the system's own parser: a clock time and `std::vector` look alike here.
            Rule(#"(?<![A-Za-z0-9:.])[0-9A-Fa-f]{0,4}(?::[0-9A-Fa-f]{0,4}){2,7}(?![A-Za-z0-9:])"#, needs: ":") { groups, _ in
                var address = in6_addr()
                return groups[0].contains { $0 != ":" && $0 != "1" } && inet_pton(AF_INET6, groups[0], &address) == 1 ? keep("<ip>") : groups[0]
            },
            // `tailscale status`: an address, the machine's name, whose it is.
            Rule { text, _ in
                text.replacingOccurrences(of: #"(\uE000<ip>\uE001[ \t]+)[A-Za-z0-9][A-Za-z0-9.-]*([ \t]+\uE000<(?:email|user)>)"#, with: "$1\u{E000}<host>\u{E001}$2", options: .regularExpression)
            },
        ]
    }
}

