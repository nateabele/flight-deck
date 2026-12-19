import Foundation

/// Every name this Mac knows and its label. One is looked for in any case, with any mark or none
/// between its words, and however ordinary a word it is: a project called `minutes` costs the report
/// its "30 minutes", since nothing else can tell whether that names a client.
struct BugReportNames: Sendable {
    private struct Name { var parts: [String]; var label: String; var isSubject = false, isMachine = false }
    private let all: [(key: String, name: Name)]
    let single: Set<String>

    /// Letters and digits only, so `Blue Heron`, `blue_heron` and `BlueHeron` are one.
    static func fold(_ text: String) -> String {
        String(text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    private static let part = try! NSRegularExpression(pattern: #"\p{Lu}+(?!\p{Ll})\p{N}*|\p{Lu}?\p{Ll}+\p{N}*|\p{N}+|[\p{L}\p{M}]+"#)

    init(_ who: BugReportRedactor.Identity) {
        var names: [String: Name] = [:]
        func add(_ raw: String, _ label: String, isSubject: Bool = false, isMachine: Bool = false) {
            let text = raw.precomposedStringWithCanonicalMapping, key = Self.fold(text)
            // A number alone is a count or a port, and the first thing to be called by a name keeps it.
            guard !key.isEmpty, !key.allSatisfy(\.isNumber), names[key] == nil, !BugReportVocabulary.ownNames.contains(key) else { return }
            let parts = Self.part.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { (text as NSString).substring(with: $0.range) }
            names[key] = Name(parts: parts, label: label, isSubject: isSubject, isMachine: isMachine)
        }
        // Before the projects: the name of the report's own stays in its plan, and an account that shares
        // it must not stay with it.
        for account in who.accounts { for name in account.names { for part in Self.parts(of: name) { add(part, account.label) } } }
        for project in who.projects.sorted(by: { $0.isSubject && !$1.isSubject }) { add((project.path as NSString).lastPathComponent, project.label, isSubject: project.isSubject) }
        for (name, label) in who.hosts where !["local", "localhost"].contains(name) { add(name, label, isMachine: true) }
        for (name, label) in who.pools { add(name, label) }
        for (name, label) in who.worktrees { add(name, label) }
        for name in who.machineNames { add(name, "<this-mac>", isMachine: true) }
        let words = who.fullName.split { !$0.isLetter && !"'’".contains($0) }.map(String.init)
        for name in [who.fullName, who.login] + words where name.count > 1 { add(name, "<user>") }
        if let first = words.first, let last = words.last, words.count > 1 { add("\(last) \(first)", "<user>"); add("\(first.prefix(1))\(last)", "<user>") }
        for project in who.projects { for folder in Self.foldersAbove(project.path) { add(folder, "<folder>") } }
        all = names.map { ($0.key, $0.value) }.sorted { ($0.key.count, $0.key) > ($1.key.count, $1.key) }
        single = Set(names.filter { $0.value.parts.count == 1 }.map(\.key))
    }

    // MARK: Parts of a name

    private static let companies: Set<String> = ["inc", "llc", "llp", "ltd", "limited", "corp", "corporation", "co", "company", "gmbh", "ag", "sa", "sas", "sarl", "srl", "bv", "nv", "ab", "as", "oy", "aps", "plc",
                                                 "pty", "pllc", "pc", "kg", "holdings", "group", "org", "organization", "organisation", "team", "workspace"]
    /// Where anyone has an address, and what anyone is called at one.
    private static let mailHosts: Set<String> = ["gmail", "googlemail", "icloud", "me", "mac", "outlook", "hotmail", "live", "msn", "yahoo", "proton", "protonmail", "pm", "fastmail", "hey", "aol", "gmx", "web", "mail", "zoho",
                                                 "users", "noreply", "github", "com", "co", "net", "org", "edu", "gov", "ac", "uk", "www"]
    private static let mailNames: Set<String> = ["me", "i", "info", "mail", "email", "hello", "hi", "contact", "admin", "office", "support", "team", "dev", "help", "billing", "accounts", "sales", "noreply", "no-reply", "root"]

    /// An organization without its `Inc.`, and both halves of an address: each is used alone.
    private static func parts(of name: String) -> [String] {
        let pieces = name.split(separator: "@", omittingEmptySubsequences: false)
        if pieces.count == 2, !name.contains(" ") {
            let local = String(pieces[0].prefix { $0 != "+" }), domain = pieces[1].split(separator: ".").map(String.init)
            return [name] + [local].filter { $0.count > 1 && !mailNames.contains($0.lowercased()) } + domain.dropLast().filter { $0.count > 1 && !mailHosts.contains($0.lowercased()) }
        }
        var words = name.split { " ,.()/&".contains($0) }.map(String.init)
        while words.count > 1, let last = words.last, companies.contains(last.lowercased()) { words.removeLast() }
        return [name, words.joined(separator: " ")] + name.split(separator: " ").map(String.init).filter { $0.contains("@") }.flatMap(parts)
    }

    /// What people put projects in and means nothing by itself.
    private static let plainFolders: Set<String> = ["users", "home", "volumes", "documents", "desktop", "downloads", "developer", "library", "projects", "project", "clients", "client", "code", "src", "source", "sources", "repos", "repositories",
                                                    "git", "github", "dev", "workspace", "workspaces", "private", "tmp", "var", "opt", "srv", "mnt", "media", "data", "root", "worktrees"]
    private static func foldersAbove(_ path: String) -> [String] {
        let parts = path.split(separator: "/").map(String.init)
        // Past `/Users/<login>`, which is looked for as the person.
        return parts.dropFirst(["Users", "home"].contains(parts.first) ? 2 : 0).dropLast().filter { $0.count > 1 && !$0.hasPrefix(".") && !plainFolders.contains($0.lowercased()) }
    }

    // MARK: Rules

    /// The words of the language, as macOS ships them. Read only when a short name needs it: `acme` may be
    /// looked for inside a longer word, and `work` may not, or every network is a project's.
    private static let language = Set(((try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.first?.isLowercase == true }.map(String.init))
    private static func isOrdinary(_ key: String) -> Bool { language.contains(key) || (key.hasSuffix("s") && language.contains(String(key.dropLast()))) }

    /// `whole` for names of several words, `single` for those of one.
    func rules(closed: Bool) -> (whole: [BugReportRules.Rule], single: [BugReportRules.Rule]) {
        // Its own project's name is all through a request's plan, and in a log it is `project-1`.
        let wanted = all.filter { closed || !$0.name.isSubject }
        let labels = Dictionary(uniqueKeysWithValues: wanted.map { ($0.key, $0.name.label) })
        func pattern(_ name: Name) -> String {
            name.parts.map { part in
                let plain = part.folding(options: .diacriticInsensitive, locale: nil), written = NSRegularExpression.escapedPattern(for: part)
                return plain == part ? written : "(?:\(written)|\(NSRegularExpression.escapedPattern(for: plain)))"
            }.joined(separator: #"[^\p{L}\p{N}\n]{0,3}"#) + (name.isMachine ? #"(?:\.(?:local|lan|home|internal))?"# : "")
        }
        func rule(_ pattern: String) -> BugReportRules.Rule {
            var rule = BugReportRules.Rule(pattern) { groups, _ in
                let key = Self.fold(groups[0]), machine = Self.fold((groups[0] as NSString).deletingPathExtension)
                // The end of a sentence of the app's, found between two words of the name, still ends it.
                let marks = groups[0].filter { $0 == "\u{E002}" || $0 == "\u{E003}" }
                return BugReportRules.keep(labels[key] ?? labels[machine] ?? "<word>") + marks
            }
            rule.isName = true
            return rule
        }
        func bounded(_ names: [(key: String, name: Name)]) -> [BugReportRules.Rule] {
            names.isEmpty ? [] : [rule("(?i)(?<![\\p{L}\\p{N}])(?:\(names.map { pattern($0.name) }.joined(separator: "|")))(?![\\p{L}\\p{N}])")]
        }
        /// `OstranderKit` names the client as well, and `WorkItem` the project called `work`.
        func inside(_ names: [(key: String, name: Name)]) -> [BugReportRules.Rule] {
            let rare = names.filter { $0.key.count > 3 && !(($0.name.parts.count == 1 || $0.key.count < 7) && Self.isOrdinary($0.key)) }
            let capitals = names.filter { $0.name.parts.count == 1 && $0.key.count > 1 }.map { ($0.name.parts[0].lowercased(), $0.name.parts[0].prefix(1).uppercased() + $0.name.parts[0].dropFirst().lowercased()) }
            func any(_ list: [String]) -> String { "(?:\(list.map(NSRegularExpression.escapedPattern).joined(separator: "|")))" }
            return (rare.isEmpty ? [] : [rule("(?i)(?:\(rare.map { pattern($0.name) }.joined(separator: "|")))")]) + (capitals.isEmpty ? [] : [
                rule("(?<![\\p{L}])\(any(capitals.map(\.0) + capitals.map(\.1)))(?=[\\p{Lu}\\p{N}])|(?<=[\\p{Ll}\\p{N}])\(any(capitals.map(\.1)))(?!\\p{Ll})"),
            ])
        }
        let many = wanted.filter { $0.name.parts.count > 1 }, one = wanted.filter { $0.name.parts.count == 1 }
        return (bounded(many) + inside(many), bounded(one) + inside(one))
    }
}
