import CryptoKit
import Foundation
import SystemConfiguration

/// The one gate into a bug report. Every file in the bundle passes `redacted`, which knows each by
/// name: its fields and what each may hold (`BugReportShape`). A file or a field it does not know is
/// not copied.
///
/// Text takes one of two ways out. What the app wrote (a log line, an error, a reason) keeps only
/// the words the app knows (`line`, `BugReportVocabulary`). What people and models wrote is prose no
/// such list fits, so it is left out altogether, but for the plan and notes of the one request the
/// report is about, the conversation when the person turned it on, and the report's own title and
/// description. On those the rules below are all there is (`text`).
///
/// Either way a name the app knows (a project, an account, a machine) becomes its label, however
/// ordinary a word it is.
struct BugReportRedactor: Sendable {
    struct Project: Sendable, Equatable {
        var path: String
        /// `project-2`. The report's own project is `project-1` when it has one.
        var label: String
        /// The one the report is about. Its name stays in prose (its plan is full of it); its path
        /// does not, because the folders above a project are often clients' names.
        var isSubject = false
        /// What its task ids start with, which need not be the folder's name.
        var taskPrefixes: Set<String> = []
    }

    /// One login of one agent. People name these for whoever pays, so the report has `account-1` for
    /// the name and for the id alike.
    struct Account: Sendable, Equatable {
        var id: String
        var label: String
        var names: [String] = []
    }

    struct Identity: Sendable, Equatable {
        var home: String
        var login: String
        var fullName: String
        var machineNames: [String] = []
        /// What the user calls each paired host and cloud machine, with its label.
        var hosts: [String: String] = [:]
        var projects: [Project] = []
        var accounts: [Account] = []
        var pools: [String: String] = [:]
        var worktrees: [String: String] = [:]
        /// The ids in Flight Deck's own files, lower case. Any other is shown as `id-3f9a2c`: some
        /// services' keys are UUIDs.
        var issued: Set<String> = []
    }

    let identity: Identity
    private let vocabulary: BugReportVocabulary
    /// New for each report, so an `id-3f9a2c` ties lines together in one and says nothing across two.
    private let salt = UUID().uuidString
    private let projects: [Project]
    /// Names of one word, folded: they give a longer word away that holds one.
    private let names: Set<String>
    private let prose: BugReportRules, closed: BugReportRules

    init(_ identity: Identity, vocabulary: BugReportVocabulary = .shared) {
        self.identity = identity
        self.vocabulary = vocabulary
        projects = identity.projects.map { var project = $0; project.path = $0.path.precomposedStringWithCanonicalMapping; return project }
            .filter { $0.path.count > 1 }.sorted { $0.path.count > $1.path.count }
        let named = BugReportNames(identity)
        names = named.single
        prose = BugReportRules(identity, named, vocabulary, closed: false)
        closed = BugReportRules(identity, named, vocabulary, closed: true)
    }

    // MARK: Files

    /// What all the files of one report may take together.
    static let patience: TimeInterval = 10

    func file(_ data: Data, named name: String) -> Data { redacted(data, named: name, until: Date() + Self.patience).data }

    /// The file as it may be sent, and a sentence for the report if any of it was dropped. Past the
    /// `deadline` what is left is dropped, never passed on as it is: a log keeps its newest lines,
    /// another file goes whole.
    func redacted(_ data: Data, named name: String, until deadline: Date) -> (data: Data, note: String?) {
        let isLate: @Sendable () -> Bool = { Date() >= deadline }
        let late = "\(name): taking private data out of it took too long, so it was left out."
        switch name {
        case "intake-plan.md":
            let text = text(String(decoding: data, as: UTF8.self), isLate: isLate)
            return text.isWhole ? (Data(text.text.utf8), nil) : (Data((text.text + "\n").utf8), "\(name): taking private data out of it took too long, so its end was left out.")
        case "transcript.jsonl":
            return lines(data, name, isLate) { json($0) }
        default:
            guard let shape = BugReportShape.files[name] else { return (Data(), "\(name): it is not a file this build knows, so it was left out.") }
            if name.hasSuffix(".jsonl") { return lines(data, name, isLate) { shape.cut($0, by: self, isLate: isLate) } }
            guard let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return (Data(), "\(name): it could not be read.") }
            let out = shape.cut(value, by: self, isLate: isLate)
            return isLate() ? (Data(), late) : (out.map { Self.encode($0, pretty: true) } ?? Data(), nil)
        }
    }

    /// A line that does not parse is dropped: it is the half of a record its writer was still writing.
    /// Newest first, so time runs out on the oldest.
    private func lines(_ data: Data, _ name: String, _ isLate: @escaping @Sendable () -> Bool, _ redact: @escaping @Sendable (Any) -> Any?) -> (data: Data, note: String?) {
        let lines = Array(data.split(separator: 0x0A).reversed())
        let (done, count) = Self.blocks(of: lines.count, isLate) { index -> Data in
            guard let value = try? JSONSerialization.jsonObject(with: lines[index], options: .fragmentsAllowed), let cut = redact(value) else { return Data() }
            return Self.encode(cut, pretty: false) + [0x0A]
        }
        return (done.reversed().reduce(into: Data()) { $0.append($1) },
                count == lines.count ? nil : "\(name): taking private data out of it took too long, so the oldest \(lines.count - count) lines were left out.")
    }

    /// `work` for each index on every core, up to the first that was not done in time: past a gap, a
    /// log would read as silence.
    private static func blocks<T>(of count: Int, _ isLate: @escaping @Sendable () -> Bool, _ work: @escaping @Sendable (Int) -> T) -> (done: [T], count: Int) {
        let size = 32, results = Results<T>((count + size - 1) / size)
        DispatchQueue.concurrentPerform(iterations: (count + size - 1) / size) { block in
            var out: [T] = []
            for index in block * size..<min(count, (block + 1) * size) {
                if isLate() { return }
                // A line makes many strings, and a thread of this pool frees none of them by itself.
                out.append(autoreleasepool { work(index) })
            }
            if !isLate() { results.set(block, out) }
        }
        let done = results.finished
        return (done, done.count)
    }

    private final class Results<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var blocks: [[T]?]
        init(_ count: Int) { blocks = Array(repeating: nil, count: count) }
        func set(_ index: Int, _ results: [T]) { lock.withLock { blocks[index] = results } }
        var finished: [T] { lock.withLock { blocks.prefix { $0 != nil }.flatMap { $0 ?? [] } } }
    }

    static func encode(_ value: Any, pretty: Bool) -> Data {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        return (try? JSONSerialization.data(withJSONObject: value, options: pretty ? options.union(.prettyPrinted) : options)) ?? Data()
    }

    // MARK: Prose

    /// JSON is redacted by value and written again: a pattern run over JSON text eats quotes and
    /// braces and leaves a file nobody can parse.
    func json(_ value: Any) -> Any { json(value, isClosed: false) }

    private func json(_ value: Any, isClosed: Bool) -> Any {
        switch value {
        case let string as String: return isClosed ? line(string) : text(string)
        case let list as [Any]: return Self.joined(list).map { json($0, isClosed: isClosed) }
        case let object as [String: Any]:
            var out: [String: Any] = [:]
            for (key, value) in object {
                let shown = vocabulary.filtered(key) == key ? key : isClosed ? line(key) : text(key)
                if Self.isSensitive(key) {
                    // Whatever is under it, as a login can be a list or an object too.
                    out[shown] = "[redacted]"
                } else if ["env", "environment"].contains(key.lowercased()), let variables = value as? [String: Any] {
                    out[shown] = variables.keys.sorted().map { isClosed ? line($0) : $0 }
                } else if Self.fixedKeys.contains(key), let string = value as? String, vocabulary.filtered(string) == string {
                    // `"effort":"max"` where a person is called Max.
                    out[shown] = string
                } else {
                    out[shown] = json(value, isClosed: isClosed)
                }
            }
            return out
        default: return value
        }
    }

    private static let sensitive = try! NSRegularExpression(pattern: #"(?i)(?:pass(?:word|wd|phrase|code)|^pass$|^pwd$|secret|credential|private_?key|api_?key|access_?key|cookie|authorization|^auth$|netrc|email|^token$|(?:access|refresh|auth|id|session|bearer|api|client)_?token$)"#)
    private static func isSensitive(_ key: String) -> Bool { sensitive.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil }
    private static let fixedKeys: Set<String> = ["type", "subtype", "role", "model", "effort", "harness", "status", "state", "stop_reason", "level", "kind", "version"]

    /// A key printed line by line can be a list of strings, where no line alone looks like one.
    static func joined(_ list: [Any]) -> [Any] {
        guard list.count > 1, let strings = list as? [String], strings.contains(where: { $0.contains("PRIVATE KEY") }) else { return list }
        return withoutKeys(strings.joined(separator: "\n")).components(separatedBy: "\n")
    }

    func text(_ raw: String) -> String { text(raw, isLate: { false }).text }

    private func text(_ raw: String, isLate: @escaping @Sendable () -> Bool) -> (text: String, isWhole: Bool) {
        guard !raw.isEmpty else { return (raw, true) }
        // Line by line, as no rule but these two reaches over the end of one.
        let lines = nested(Self.withoutKeys(Self.plain(raw)), isClosed: false).components(separatedBy: "\n")
        let (done, count) = Self.blocks(of: lines.count, isLate) { Self.unmarked(prose.apply(lines[$0], self)) }
        return (done.joined(separator: "\n"), count == lines.count)
    }

    // MARK: What the app wrote

    /// `raw` with the app's own words, numbers, times and labels, and nothing else.
    func line(_ raw: String, limit: Int = 4000) -> String {
        guard !raw.isEmpty else { return raw }
        // Cut twice: here so that no line costs more than its share, and at the end to the size asked
        // for, so that a secret is whole when the rules look at it.
        let source = raw.utf8.count > limit * 4 ? String(raw.prefix(limit * 4)) : raw
        let text = nested(Self.withoutKeys(Self.plain(source)), isClosed: true).components(separatedBy: "\n").map { closed.apply($0, self) }.joined(separator: "\n")
        let out = Self.unmarked(vocabulary.filtered(text, names: names))
        return raw.count <= limit && out.count <= limit * 2 ? out : BugReportShape.clipped(out, limit)
    }

    /// The value of a field whose words are fixed (a state, a model, the app's own sentence). No name
    /// is looked for: `max` is an effort here, whoever else is called Max.
    func code(_ raw: String) -> String { vocabulary.filtered(String(Self.plain(raw).prefix(1000))) }

    // MARK: One value, one label

    func id(_ raw: String) -> String {
        if UUID(uuidString: raw) != nil { return uuid(raw) }
        return raw.count <= 8 && vocabulary.filtered(raw) == raw || Self.matches(Self.reference, raw) ? raw : reference(raw)
    }

    func uuid(_ raw: String) -> String {
        let lower = raw.lowercased()
        return identity.accounts.first { $0.id.lowercased() == lower }?.label ?? (identity.issued.contains(lower) ? raw : reference(lower))
    }

    private static let reference = try! NSRegularExpression(pattern: "^id-[0-9a-f]{6}$")
    private static let label = try! NSRegularExpression(pattern: "^(?:project|host|account|pool|worktree)-(?:\\d+|\\?)$")
    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool { regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }

    /// What ties two mentions together, where the thing itself is somebody's word.
    func reference(_ raw: String) -> String {
        if Self.matches(Self.reference, raw) { return raw }
        return "id-" + SHA256.hash(data: Data((salt + raw).utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    func host(_ raw: String) -> String { labelled(raw, identity.hosts, "host", fixed: ["local", "localhost"]) }
    func pool(_ raw: String) -> String { labelled(raw, identity.pools, "pool") }
    func account(_ raw: String) -> String {
        identity.accounts.first { $0.id.lowercased() == raw.lowercased() || $0.names.contains(raw) }?.label ?? labelled(raw, [:], "account")
    }
    private func labelled(_ raw: String, _ labels: [String: String], _ kind: String, fixed: Set<String> = []) -> String {
        labels[raw] ?? (fixed.contains(raw) || (raw.hasPrefix(kind) && Self.matches(Self.label, raw)) ? raw : "\(kind)-?")
    }

    private static let taskID = try! NSRegularExpression(pattern: "^(.+)-(\(BugReportVocabulary.taskSuffix))$")

    /// `project-2-4f2`: whose task it is and the random end of its id.
    func task(_ raw: String) -> String {
        guard let match = Self.taskID.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) else { return reference(raw) }
        let prefix = (raw as NSString).substring(with: match.range(at: 1)), end = (raw as NSString).substring(with: match.range(at: 2))
        if Self.matches(Self.label, prefix) { return raw }
        let folded = BugReportNames.fold(prefix)
        let owner = projects.first { $0.taskPrefixes.contains(prefix) } ?? projects.first { BugReportNames.fold(($0.path as NSString).lastPathComponent) == folded }
        return "\(owner?.label ?? "project-?")-\(end)"
    }

    /// A path that is a whole value: its project, how deep it is, and what kind of file.
    func place(_ raw: String) -> String {
        if raw.range(of: "^(?:project-(?:\\d+|\\?)(?:/…(?:\\.[a-z0-9]{1,12})?)*|<path>(?:\\.[a-z0-9]{1,12})?)$", options: .regularExpression) != nil { return raw }
        let path = Self.plain(raw)
        guard path.hasPrefix("/") || path.hasPrefix("~") else { return "<path>" }
        return shown(path, isClosed: true)
    }

    // MARK: Paths

    private static let agentFolders: Set<String> = [".claude", ".codex", ".gemini", ".grok", ".config", ".local"]
    private static let agentParts: Set<String> = ["projects", "sessions", "archived_sessions", "worktrees", "plugins", "skills", "agents", "commands", "hooks", "todos", "logs", "tmp", "state",
                                                  "share", "bin", "settings.json", "settings.local.json", "config.toml", "claude.md", "agents.md"]
    private static let systemRoots = ["/usr/", "/bin/", "/sbin/", "/System/", "/Library/", "/dev/", "/opt/homebrew/"]

    /// `whole` is one path and nothing else. The folders people make are named for what they work on,
    /// so what is left of one is where it starts, how deep it goes and how it ends.
    private func shown(_ whole: String, isClosed: Bool) -> String {
        var path = whole
        if path.hasPrefix("~/") || path == "~" { path = identity.home + path.dropFirst() }
        func rest(of root: String) -> Substring? {
            guard let range = path.range(of: root, options: [.anchored, .caseInsensitive]), range.upperBound == path.endIndex || path[range.upperBound] == "/" else { return nil }
            return path[range.upperBound...]
        }
        func masked(_ rest: Substring, keep: (Int, String) -> String? = { _, _ in nil }) -> String {
            let parts = rest.split(separator: "/").map(String.init)
            return parts.enumerated().map { index, part in
                let ending = (part as NSString).pathExtension.lowercased()
                return "/" + (["…", "..", "."].contains(part) ? part : keep(index, part) ?? (index == parts.count - 1 && BugReportVocabulary.extensions.contains(ending) ? "….\(ending)" : "…"))
            }.joined()
        }
        /// For the app's and the system's own folders.
        func known(_ index: Int, _ part: String) -> String? {
            UUID(uuidString: part) != nil ? uuid(part) : vocabulary.survives(part, names) && !names.contains(BugReportNames.fold(part)) ? part : nil
        }
        for project in projects { if let rest = rest(of: project.path) { return project.label + masked(rest) } }
        let state = identity.home + "/Library/Application Support/Flight Deck"
        if let rest = rest(of: state) { return "~/Library/Application Support/Flight Deck" + masked(rest, keep: known) }
        if let rest = rest(of: "/Applications/Flight Deck.app") { return "/Applications/Flight Deck.app" + masked(rest, keep: known) }
        var inHome = identity.home.count > 1 ? rest(of: identity.home) : nil
        if inHome == nil, let other = path.range(of: "^/(?:Users|home)/[^/]+", options: .regularExpression) { inHome = path[other.upperBound...] }
        if inHome == nil, path.hasPrefix("~") { inHome = path[(path.firstIndex(of: "/") ?? path.endIndex)...] }
        if let inHome {
            let first = inHome.split(separator: "/").first.map(String.init) ?? ""
            return "~" + masked(inHome) { index, part in Self.agentFolders.contains(first) && (index == 0 || (index == 1 && Self.agentParts.contains(part.lowercased()))) ? part : nil }
        }
        if Self.systemRoots.contains(where: { path.hasPrefix($0) }) { return masked(path[...], keep: known) }
        // `/reload-plugins` is a command, and one part on its own.
        if isClosed, path.split(separator: "/").count == 1 { return masked(path[...], keep: known) }
        return masked(path[...]) { index, part in index == 0 && BugReportRules.roots.contains(part) ? part : nil }
    }

    /// Every path in `text`. Closed text takes any that starts with a slash, prose only those under a
    /// root of a file system: `/api/v1/users` in a plan is a route.
    func paths(in text: String, _ roots: NSRegularExpression, isClosed: Bool) -> String {
        guard text.contains("/") || text.contains("~") else { return text }
        var out = "", at = text.startIndex
        for match in roots.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text), range.lowerBound >= at, !text[range].hasPrefix(BugReportVocabulary.open) else { continue }
            let start = range.lowerBound
            let home = text[range].hasPrefix("$") ? text[range] : nil
            let body = home == nil ? start : range.upperBound
            out += text[at..<start]
            let full = { (end: String.Index) in (home == nil ? "" : "~") + text[body..<end] }
            // The whole of a folder the app knows, spaces and all, then only what follows it.
            let expanded = text[start] == "~" && (text.index(after: start) == text.endIndex || text[text.index(after: start)] == "/")
            var known: String.Index?, isOwn = false
            for (path, isSubject) in projects.map({ ($0.path, $0.isSubject) }) + [(identity.home + "/Library/Application Support/Flight Deck", false), ("/Applications/Flight Deck.app", false)] {
                let written = expanded || home != nil ? (path.hasPrefix(identity.home + "/") ? String(path.dropFirst(identity.home.count)) : nil) : path
                guard let written, let found = text.range(of: written, options: [.anchored, .caseInsensitive], range: (expanded ? text.index(after: start) : body)..<text.endIndex),
                      found.upperBound == text.endIndex || !(text[found.upperBound].isLetter || text[found.upperBound].isNumber || "-_".contains(text[found.upperBound])) else { continue }
                known = found.upperBound; isOwn = isSubject
                break
            }
            var end = known ?? start
            if known == nil || (text[end...].hasPrefix("/") && !(isOwn && !isClosed)) {
                end = Self.end(of: text, from: end, quote: start == text.startIndex ? nil : text[text.index(before: start)], isClosed: isClosed)
            }
            out += BugReportVocabulary.open + shown(full(end), isClosed: isClosed) + BugReportVocabulary.close
            at = end
        }
        return out + text[at...]
    }

    /// Where the path that starts at `start` ends. A space does not end one: `Divorce Papers/plan.md`.
    /// In closed text it does, since what follows must still pass the vocabulary, and an error would
    /// lose the words after its path.
    private static func end(of text: String, from start: String.Index, quote: Character?, isClosed: Bool) -> String.Index {
        if let quote, "\"'`“‘".contains(quote) {
            let closing: Character = quote == "“" ? "”" : quote == "‘" ? "’" : quote
            var at = start
            while at < text.endIndex, text[at] != "\n" {
                let next = text.index(after: at)
                // `Bob's Clinic` in single quotes.
                if text[at] == closing, next == text.endIndex || !(text[next].isLetter || text[next].isNumber) { return at }
                at = next
            }
        }
        let line = text[start...].prefix { !"\n<>|\"`\u{E000}\u{E001}".contains($0) }
        func word(_ from: String.Index) -> String.Index {
            var at = from
            while at < line.endIndex, !line[at].isWhitespace, !",;:)]}".contains(line[at]) {
                let next = line.index(after: at)
                if line[at] == "'", next == line.endIndex || !line[next].isLetter { break }
                at = next
            }
            while at > from, ".!?".contains(line[line.index(before: at)]) { at = line.index(before: at) }
            return at
        }
        func hasEnding(_ part: Substring) -> Bool { BugReportVocabulary.extensions.contains((String(part) as NSString).pathExtension.lowercased()) }
        var end = word(start)
        guard !isClosed else { return end }
        while let slash = line[end...].firstIndex(of: "/"), let last = line[..<end].lastIndex(of: "/"), end != line.endIndex {
            let gap = line[line.index(after: last)..<slash]
            // Another path begins, or this one had ended with a file.
            if gap.count > 255 || gap.last?.isWhitespace != false || gap.contains("~") || gap.hasSuffix(":") || hasEnding(line[line.index(after: last)..<end]) { break }
            end = max(word(line.index(after: slash)), line.index(after: slash))
        }
        // `…/Divorce Papers` at the end: the words of a name, as far as they are capitalised.
        if let last = line[..<end].lastIndex(of: "/"), !hasEnding(line[last..<end]) {
            while end < line.endIndex, line[end] == " ", let next = line[line.index(after: end)...].first, next.isUppercase || next.isNumber || "(&-".contains(next) {
                let after = word(line.index(after: end))
                guard after > line.index(after: end) else { break }
                end = after
                if hasEnding(line[..<end]) { break }
            }
        }
        return end
    }

    // MARK: Before any rule

    /// One form for every letter, and nothing a reader cannot see: a mark between two letters would
    /// hide a name from every rule here.
    static func plain(_ raw: String, keepingMarks: Bool = false) -> String {
        var out = String.UnicodeScalarView()
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar == "\n" || scalar == "\t" || (0x20..<0x7F).contains(scalar.value) { out.append(scalar); continue }
            if scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}" { out.append("\n"); continue }
            if keepingMarks, scalar == "\u{E000}" || scalar == "\u{E001}" { out.append(scalar); continue }
            if scalar.properties.isDefaultIgnorableCodePoint { continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned: continue
            case .spaceSeparator: out.append(" ")
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    private static func unmarked(_ text: String) -> String {
        guard text.contains(where: { $0 == "\u{E000}" || $0 == "\u{E001}" }) else { return text }
        return text.filter { $0 != "\u{E000}" && $0 != "\u{E001}" }
    }

    private static let wholeKey = try! NSRegularExpression(pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|\z)"#)
    private static let keyEnd = try! NSRegularExpression(pattern: #"-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#)

    /// A private key to its END line, or to the end of a text that was cut inside it. An END line with
    /// no BEGIN is the other half: what stands before it goes, as far back as it can be a key.
    static func withoutKeys(_ text: String) -> String {
        guard text.contains("PRIVATE KEY") else { return text }
        var out = wholeKey.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[redacted key]")
        while let match = keyEnd.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)), let end = Range(match.range, in: out) {
            let body = out[..<end.lowerBound].unicodeScalars.reversed().prefix { scalar in
                (0x30...0x39).contains(scalar.value) || (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) || "+/=\\,\"' \t\n".unicodeScalars.contains(scalar)
            }
            let start = out.unicodeScalars.index(end.lowerBound, offsetBy: -body.count)
            out.replaceSubrange(start..<end.upperBound, with: "[redacted key]")
        }
        return out
    }

    /// JSON inside a string, parsed and redacted by value like any other: in it an escaped quote or
    /// newline stands where the rules look for the edge of a word. Text with nothing to take out of it
    /// is left as it was written.
    func nested(_ text: String, isClosed: Bool) -> String {
        guard text.contains("{") || text.contains("[") else { return text }
        let bytes = Array(text.utf8)
        var out: [UInt8] = [], at = 0, copied = 0, tries = 0
        while at < bytes.count, tries < 200 {
            guard bytes[at] == UInt8(ascii: "{") || bytes[at] == UInt8(ascii: "["),
                  let first = bytes[(at + 1)...].first(where: { ![0x20, 0x0A, 0x09].contains($0) }),
                  bytes[at] == UInt8(ascii: "{") ? first == UInt8(ascii: "\"") : "{[\"".utf8.contains(first) else { at += 1; continue }
            tries += 1
            guard let end = Self.closing(bytes, at), let value = try? JSONSerialization.jsonObject(with: Data(bytes[at...end])) else { at += 1; continue }
            let redacted = json(value, isClosed: isClosed)
            if !(redacted as AnyObject).isEqual(value) {
                out += bytes[copied..<at]
                out += Array(Self.encode(redacted, pretty: false))
                copied = end + 1
            }
            at = end + 1
        }
        return copied == 0 ? text : String(decoding: out + bytes[copied...], as: UTF8.self)
    }

    private static func closing(_ bytes: [UInt8], _ start: Int) -> Int? {
        var depth = 0, inString = false, at = start
        while at < min(bytes.count, start + 400_000) {
            switch bytes[at] {
            case UInt8(ascii: "\\") where inString: at += 1
            case UInt8(ascii: "\""): inString.toggle()
            case UInt8(ascii: "{") where !inString, UInt8(ascii: "[") where !inString: depth += 1
            case UInt8(ascii: "}") where !inString, UInt8(ascii: "]") where !inString:
                depth -= 1
                if depth == 0 { return at }
            default: break
            }
            at += 1
        }
        return nil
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
