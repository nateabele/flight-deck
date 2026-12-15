import CryptoKit
import Foundation
import SystemConfiguration

/// The one gate into a bug report. Every file in the bundle passes `redacted`, which knows each by
/// name: its fields and what each may hold (`BugReportShape`). A file or a field it does not know is
/// not copied.
///
/// Text takes one of two ways out. What the app wrote (a log line, an error, a reason) keeps only
/// the app's own sentences and what is plainly no name (`line`, `BugReportVocabulary`). What people and
/// models wrote is prose no such list fits, so it is left out altogether (`error` takes the known errors
/// out of what an agent printed), but for the plan and notes of the one request the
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
            return lines(data, name, isLate) { json($0, isClosed: false, isLate) }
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
    func json(_ value: Any) -> Any { json(value, isClosed: false, { false }) }

    private func json(_ value: Any, isClosed: Bool, _ isLate: @escaping @Sendable () -> Bool) -> Any {
        // What comes after time is up is dropped with its line (`blocks`).
        if isLate() { return "" }
        switch value {
        case let string as String: return isClosed ? line(string, isLate: isLate) : text(string, isLate: isLate).text
        case let list as [Any]: return Self.joined(list).map { json($0, isClosed: isClosed, isLate) }
        case let object as [String: Any]:
            var out: [String: Any] = [:]
            for (key, value) in object {
                let shown = self.key(key, isClosed: isClosed)
                if Self.isSensitive(key) {
                    // Whatever is under it, as a login can be a list or an object too.
                    out[shown] = "[redacted]"
                } else if ["env", "environment"].contains(key.lowercased()), let variables = value as? [String: Any] {
                    out[shown] = variables.keys.sorted().map { isClosed ? line($0) : $0 }
                } else if key == "effort", let string = value as? String, Self.efforts.contains(string) {
                    // `max`, where a person is called Max.
                    out[shown] = string
                } else if isClosed, Self.fixedKeys.contains(key), let string = value as? String, !closed.hasNames(string, self) {
                    out[shown] = vocabulary.filtered(Self.plain(string), isValue: true)
                } else {
                    out[shown] = json(value, isClosed: isClosed, isLate)
                }
            }
            return out
        default: return value
        }
    }

    /// A key is a word like any other, and can be a project's path or its name.
    private func key(_ key: String, isClosed: Bool) -> String {
        let isPlain = key.utf8.count < 64 && key.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_") }
        // A login's settings can have the key itself for one: `{"ghp_…": {"user": …}}`.
        guard isPlain, SecretRedaction.redact(key) == key, !(isClosed ? closed : prose).hasNames(key, self) else { return isClosed ? line(key, limit: 200) : text(key) }
        return isClosed ? vocabulary.filtered(key, isValue: true) : key
    }

    private static let sensitive = try! NSRegularExpression(pattern: #"(?i)(?:pass(?:word|wd|phrase|code)|^pass$|^pwd$|secret|credential|private_?key|api_?key|access_?key|cookie|authorization|^auth$|netrc|email|^token$|(?:access|refresh|auth|id|session|bearer|api|client)_?token$)"#)
    private static func isSensitive(_ key: String) -> Bool { sensitive.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil }
    private static let efforts: Set<String> = ["minimal", "low", "medium", "high", "xhigh", "max", "ultra", "none"]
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
        let lines = nested(Self.withoutKeys(Self.plain(raw)), isClosed: false, isLate).components(separatedBy: "\n")
        let (done, count) = Self.blocks(of: lines.count, isLate) { index -> String in
            let line = lines[index]
            // No person wrote it as one line, and what did is data.
            if line.utf16.count > Self.longest { return BugReportShape.length(line) }
            return prose.apply(line, self, isLate: isLate).map(Self.unmarked) ?? ""
        }
        return (done.joined(separator: "\n"), count == lines.count)
    }

    /// A paragraph of a plan is one line, and a long one has a few thousand characters.
    private static let longest = 20_000

    // MARK: What the app wrote

    /// `raw` with the app's own words, numbers, times and labels, and nothing else.
    func line(_ raw: String, limit: Int = 4000, isLate: @escaping @Sendable () -> Bool = { false }) -> String {
        guard !raw.isEmpty else { return raw }
        let out = lines(raw, limit: limit, isLate).map { closedLine($0, isLate) }.joined(separator: "\n")
        return raw.count <= limit && out.count <= limit * 2 ? out : BugReportShape.clipped(out, limit)
    }

    private func lines(_ raw: String, limit: Int, _ isLate: @escaping @Sendable () -> Bool) -> [String] {
        // Cut twice: here so that no line costs more than its share, and at the end to the size asked
        // for, so that a secret is whole when the rules look at it.
        let source = raw.utf8.count > limit * 4 ? String(raw.prefix(limit * 4)) : raw
        return nested(Self.withoutKeys(Self.plain(source)), isClosed: true, isLate).components(separatedBy: "\n")
    }
    private func closedLine(_ line: String, _ isLate: @escaping @Sendable () -> Bool) -> String {
        closed.apply(line, self, isLate: isLate).map { Self.unmarked(vocabulary.filtered($0, names: names)) } ?? ""
    }

    /// `raw` without what stands in it between “ and ”, where the app quotes a title. To the last ”, as a
    /// title can have one of its own; and to the end without any, as a title can be cut.
    func quoting(_ raw: String, isLate: @escaping @Sendable () -> Bool = { false }) -> String {
        guard let open = raw.firstIndex(of: "\u{201C}") else { return line(raw, isLate: isLate) }
        let start = raw.index(after: open), end = raw[start...].lastIndex(of: "\u{201D}") ?? raw.endIndex, quoted = String(raw[start..<end])
        // A file the person edited passes here a second time.
        return line(String(raw[..<start]), isLate: isLate) + (BugReportShape.isLength(quoted) ? quoted : BugReportShape.length(quoted)) + line(String(raw[end...]), isLate: isLate)
    }

    /// The errors in what an agent or its program printed, each a sentence that is known beforehand with
    /// its values masked, and how long it all was. What an agent prints is the project's: its sentences,
    /// its code, its client's words, and none of those is a fact about the app.
    func error(_ raw: String, limit: Int = 2000, isLate: @escaping @Sendable () -> Bool = { false }) -> String {
        guard !raw.isEmpty, !BugReportShape.isLength(raw) else { return raw }
        var found: [String] = []
        for line in lines(raw, limit: 8000, isLate) where found.count < 12 {
            let line = line.replacingOccurrences(of: BugReportVocabulary.edge, with: "")
            let exits = Self.exit.matches(in: line, range: NSRange(line.startIndex..., in: line)).map { (line as NSString).substring(with: $0.range) }
            for error in vocabulary.errors(in: line) + exits where !found.contains(where: { $0.contains(error) }) {
                let shown = quoting(error, isLate: isLate).replacingOccurrences(of: #"<(?:word|file|path|number)[^>]*>(?:[\s,;:.()"'-]*<(?:word|file|path|number)[^>]*>)+"#, with: "<words>", options: .regularExpression)
                if !found.contains(shown) { found.append(shown) }
            }
        }
        return (found.joined(separator: "\n").prefix(limit) + (found.isEmpty ? "" : "\n")) + BugReportShape.length(raw)
    }

    private static let exit = try! NSRegularExpression(pattern: #"(?i)\b(?:exited|exit code|exit status|signal)(?: with)?(?: code| status)? -?\d{1,3}\b"#)

    /// The value of a field whose words are fixed (a state, a model, the app's own sentence). No name
    /// is looked for: `max` is an effort here, whoever else is called Max.
    func code(_ raw: String) -> String { Self.unmarked(vocabulary.filtered(vocabulary.marked(String(Self.unmarked(Self.plain(raw)).prefix(1000))), isValue: true)) }
    private static let frame = try! NSRegularExpression(pattern: #"^(\s*\*?\d+\s+)(.{1,300}) (\+ \d+ \()([\w .+-]{1,80})( \+ \d+\).{0,60})$"#)

    /// A line of a report of a hang: how often the process was seen in a function, or a fact.
    func hang(_ raw: String) -> String {
        guard let match = Self.frame.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) else { return line(raw, limit: 400) }
        let parts = (1...5).map { (raw as NSString).substring(with: match.range(at: $0)) }
        return parts[0] + symbol(parts[1]) + " " + parts[2] + symbol(parts[3]) + line(parts[4], limit: 100)
    }

    /// The name of a function in a crash.
    func symbol(_ raw: String) -> String { vocabulary.symbol(Self.unmarked(Self.plain(raw))) }

    // MARK: One value, one label

    func id(_ raw: String) -> String {
        if UUID(uuidString: raw) != nil { return uuid(raw) }
        return raw.count <= 8 && vocabulary.filtered(raw, isValue: true) == raw || Self.matches(Self.reference, raw) ? raw : reference(raw)
    }

    func uuid(_ raw: String) -> String {
        let lower = raw.lowercased()
        return identity.accounts.first { $0.id.lowercased() == lower }?.label ?? (identity.issued.contains(lower) ? raw : reference(lower))
    }

    private static let reference = try! NSRegularExpression(pattern: "^id-[0-9a-f]{6}$")
    private static let label = try! NSRegularExpression(pattern: "^(?:project|host|account|pool|worktree)-(?:\\d+|\\?)$")
    /// Whether a name of this Mac is in `text`.
    func hasNames(_ text: String) -> Bool { closed.hasNames(text, self) }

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
        var path = whole.replacingOccurrences(of: BugReportVocabulary.edge, with: "")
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
            UUID(uuidString: part) != nil ? uuid(part) : vocabulary.survives(part, names, isValue: true) && !names.contains(BugReportNames.fold(part)) ? part : nil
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
            var length = 0
            // As long as a path can be.
            while at < text.endIndex, text[at] != "\n", length < 1024 {
                length += 1
                let next = text.index(after: at)
                // `Bob's Clinic` in single quotes.
                if text[at] == closing, next == text.endIndex || !(text[next].isLetter || text[next].isNumber) { return at }
                at = next
            }
        }
        let line = text[start...].prefix(1024).prefix { !"\n<>|\"`\u{E000}\u{E001}".contains($0) }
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
        for scalar in withoutCodes(raw, keepingMarks: keepingMarks).precomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar == "\n" || scalar == "\t" || (0x20..<0x7F).contains(scalar.value) { out.append(scalar); continue }
            if scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}" { out.append("\n"); continue }
            if (0xE000...0xE004).contains(scalar.value) { out.append(scalar); continue }
            if scalar.properties.isDefaultIgnorableCodePoint { continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned: continue
            case .spaceSeparator: out.append(" ")
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// The codes a terminal takes for itself: colours, the cursor, titles and links, in the character and
    /// in every way it is written out (`\u001b`, `\x1b`, `\033`, `\e`, `%1B`, `^[`). With only the escape
    /// character taken out, `[32m` stood right before the key it had coloured, and no rule knew it for the
    /// start of a word (second review, N1). Each leaves the mark of an edge (`BugReportRules.apply`).
    private static let codes: NSRegularExpression = {
        let escape = #"(?:[\u001B\u241B]|\\{1,16}(?:u\{?0{0,6}1[bB]\}?|x1[bB]|033|e(?=[\[\]()PX^_]|[78=>DEHMNOZ](?![a-z])))|%(?:25){0,4}1[bB]|\^\[(?=\[[\d;?]|\]\d|[78=>cDEHMNOZ][A-Za-z0-9_/-]{16}))"#
        let short = #"(?:[\u009B]|\\{1,16}(?:u009[bB]|x9[bB]|233)|%(?:25){0,4}(?:C2%(?:25){0,4})?9[bB])"#
        let end = #"(?:[\u0007\u009C]|\\{1,16}(?:u0007|x07|007|a(?![a-z]))|\#(escape)\\{1,16})"#
        return try! NSRegularExpression(pattern: [
            // A title or a link, with its text: to its end, or to the line's.
            #"(?:\#(escape)[\]PX^_]|[\u009D\u0090\u0098\u009E\u009F])(?:(?!\#(end))[^\n]){0,2000}+(?:\#(end)|(?=\n)|\z|)"#,
            // A code with its numbers, if it has any, to its letter. The letter stays, between two edges, where
            // it could be the key's own first: both `ESC[A` and the cut `ESC[` stand before `AKIA…`.
            #"(?:\#(escape)\[|\#(short))[0-9:;<=>?]{0,64}[ -/]{0,4}(?:[mKJHhl]|([@-~]))"#,
            // A code of one character, and the choice of an alphabet. They stay for the same reason.
            #"\#(escape)([()*+][0-9A-Z]|[0-9A-Za-z=>])"#, escape, #"[\u009B\u0090\u009D]"#,
            // One whose escape character something has already taken out.
            #"\[\d{1,3}(?:;\d{1,3}){0,8}m(?!\])"#,
        ].joined(separator: "|"))
    }()
    private static let codeBytes: Set<UInt8> = [0x1B, UInt8(ascii: "\\"), UInt8(ascii: "%"), UInt8(ascii: "["), 0xC2, 0xE2, 0xEE]

    /// What can stand between two letters of a key and leave it a key to a reader: a thin space, an accent of
    /// its own, half of a character, and those and others written out.
    private static let split: NSRegularExpression = {
        let mark = #"(?:[\p{M}\p{Cf}\u00A0\u2000-\u200A\u202F\u205F\u3000\uFFFD\uE004]|&(?:#\d{1,6}|#[xX][0-9A-Fa-f]{1,5}|[A-Za-z]{2,20});|\\{1,16}u(?:[dD][89A-Fa-f][0-9A-Fa-f]{2}|20[0-6][0-9A-Fa-f]|00[aA][0dD]|03[0-6][0-9A-Fa-f]|3000|[fF][eE][0fF][0-9A-Fa-f]|[fF]{3}[dD]))"#
        return try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_+/=.-])[A-Za-z0-9_+/=.-]{1,400}+(?:\#(mark){1,8}+[A-Za-z0-9_+/=.-]{1,400}+){1,400}+"#)
    }()
    private static let marks = try! NSRegularExpression(pattern: #"&#?[A-Za-z0-9]{1,20};|\\{1,16}u[0-9A-Fa-f]{4}|[^A-Za-z0-9_+/=.-]+"#)

    /// `raw` with each key in one piece that something had split, and nothing else changed.
    private static func withWholeKeys(_ raw: String) -> String {
        guard raw.utf8.contains(where: { $0 > 0x7F || $0 == UInt8(ascii: "&") || $0 == UInt8(ascii: "\\") }) else { return raw }
        // Apart from its accent, or `p` with one is a letter no key has.
        let text = raw.decomposedStringWithCanonicalMapping as NSString
        var out = "", at = 0
        for match in split.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            let run = text.substring(with: match.range)
            guard let whole = joinedKey(in: run) else { continue }
            out += text.substring(with: NSRange(location: at, length: match.range.location - at)) + whole
            at = match.range.location + match.range.length
        }
        return at == 0 ? raw : out + text.substring(from: at)
    }

    /// `run` from where a key starts in it without its marks, or nil when none does.
    private static func joinedKey(in run: String) -> String? {
        let text = run as NSString, gaps = marks.matches(in: run, range: NSRange(location: 0, length: text.length)).map(\.range)
        var starts = [0] + gaps.map { $0.location + $0.length }
        // A word or two can stand before it, joined to it by the same marks; nobody writes forty.
        starts = Array(starts.prefix(40))
        for start in starts {
            let joined = marks.stringByReplacingMatches(in: run, range: NSRange(location: start, length: text.length - start), withTemplate: "")
            let whole = (joined as NSString).substring(from: start)
            if SecretRedaction.redact(whole) != whole { return text.substring(to: start) + whole }
        }
        return nil
    }

    /// The end of a code that was cut off with the text before it: `2mghp_…`.
    private static let half = try! NSRegularExpression(pattern: #"\A(?:\[?[0-9;:?]{0,20}[@-~])(?=\S{12})"#)
    private static func withEdgeAfterHalf(_ text: String) -> String {
        guard let first = text.utf8.first, first == UInt8(ascii: "[") || first == UInt8(ascii: ";") || first == UInt8(ascii: "m") || (0x30...0x39).contains(first),
              let match = half.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else { return text }
        let head = (text as NSString).substring(with: match.range), rest = (text as NSString).substring(from: match.range.length), key = String(rest.prefix(400))
        // Only before a key: an id that begins with digits must stay whole.
        guard let start = SecretRedaction.redact(key).first, start == "[", key.first != "[" else { return text }
        return head + "\u{E004}" + rest
    }

    private static func withoutCodes(_ raw: String, keepingMarks: Bool) -> String { withEdgeAfterHalf(withWholeKeys(withoutSequences(raw, keepingMarks: keepingMarks))) }

    private static func withoutSequences(_ raw: String, keepingMarks: Bool) -> String {
        guard raw.utf8.contains(where: codeBytes.contains) else { return raw }
        // The marks are this file's own. The edge may come back in, from a string inside another.
        let text = keepingMarks || !raw.utf8.contains(0xEE) ? raw : String(String.UnicodeScalarView(raw.unicodeScalars.filter { !(0xE000...0xF8FF).contains($0.value) || $0.value == 0xE004 }))
        let range = NSRange(text.startIndex..., in: text)
        guard codes.firstMatch(in: text, range: range) != nil else { return text }
        return codes.stringByReplacingMatches(in: text, range: range, withTemplate: "\u{E004}$1$2\u{E004}")
    }

    private static func unmarked(_ text: String) -> String {
        guard text.utf8.contains(0xEE) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !(0xE000...0xE004).contains($0.value) }))
    }

    private static let wholeKey = try! NSRegularExpression(pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|\z)"#)
    private static let keyEnd = try! NSRegularExpression(pattern: #"-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#)

    /// A private key to its END line, or to the end of a text that was cut inside it. An END line with
    /// no BEGIN is the other half: what stands before it goes, as far back as it can be a key.
    static func withoutKeys(_ text: String) -> String {
        guard text.contains("PRIVATE KEY") else { return text }
        var out = wholeKey.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[redacted key]")
        var halves = 0
        while let match = keyEnd.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)), let end = Range(match.range, in: out) {
            halves += 1
            // Nobody has so many: text made to be slow.
            if halves > 40 { return "[redacted key]" }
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
    func nested(_ text: String, isClosed: Bool, _ isLate: @escaping @Sendable () -> Bool = { false }) -> String {
        guard text.utf8.contains(UInt8(ascii: "{")) || text.utf8.contains(UInt8(ascii: "[")) else { return text }
        let bytes = Array(text.utf8)
        var out: [UInt8] = [], at = 0, copied = 0, tries = 0
        while at < bytes.count, tries < 200, !isLate() {
            guard bytes[at] == UInt8(ascii: "{") || bytes[at] == UInt8(ascii: "["),
                  let first = bytes[(at + 1)...].first(where: { ![0x20, 0x0A, 0x09].contains($0) }),
                  bytes[at] == UInt8(ascii: "{") ? first == UInt8(ascii: "\"") : "{[\"".utf8.contains(first) else { at += 1; continue }
            tries += 1
            guard let end = Self.closing(bytes, at), let value = try? JSONSerialization.jsonObject(with: Data(bytes[at...end])) else { at += 1; continue }
            let redacted = json(value, isClosed: isClosed, isLate)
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
