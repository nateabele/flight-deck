import Foundation

/// The words Flight Deck can write itself, and the filter that lets no other word into a report.
///
/// A pattern finds the secrets someone thought of; each review found more that nobody had. This is
/// the other way round: a log line is the app's own sentence with a few foreign words in it, so a
/// word the app does not know is what must go. The list is made from the sources at build time
/// (`scripts/bug-report-vocabulary.py`).
///
/// What it cannot see is an ordinary word that is also a name here. `BugReportRedactor` replaces
/// those with their labels before the text gets this far.
struct BugReportVocabulary: Sendable {
    private let words: Set<String>

    init(words: Set<String>) { self.words = words }

    static var file: URL? { Bundle(for: SessionStore.self).url(forResource: "bug-report-vocabulary", withExtension: "txt") }
    /// A build without its list knows no word, so its reports say too little rather than too much.
    static let shared = BugReportVocabulary(words: Set((file.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "").split(separator: "\n").map(String.init)))

    /// The product's and the agents' names are in every report, so in one they tell nothing. A
    /// project folder called `claude`, or a person called Claude, must not rename every agent.
    static let ownNames: Set<String> = ["claude", "codex", "gemini", "grok", "opencode", "flightdeck", "openai", "anthropic"]

    /// What kind of file it was is a fact about the bug, whatever its name.
    static let extensions = Set("""
        bash c cfg conf cpp crash cs css csv db dmg docx env erl ex exs fish gif go gz h hcl hpp html ini ipynb ips java jpeg jpg js json jsonl jsx key kt lock log lua m md
        mjs mm mov mp3 mp4 patch pdf pem php plist png pptx py rb rs scss sh sock sql sqlite strings svelte svg swift tar tf toml ts tsv tsx txt vue wav xcodeproj xlsx xml yaml
        yml zip zsh
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    // MARK: The filter

    /// Redacted text the filter must not judge again stands between these two, which no text from
    /// outside keeps (`BugReportRedactor.plain`).
    static let open = "\u{E000}", close = "\u{E001}"

    /// What stays as it is (redacted text, a time, an address in memory), then a run of words, then
    /// what is neither a word nor common punctuation.
    private static let token = try! NSRegularExpression(pattern: """
        (\u{E000}[^\u{E000}\u{E001}]*\u{E001}\
        |(?<![\\w])\\d{4}-\\d\\d-\\d\\d(?:[T ]\\d\\d:\\d\\d(?::\\d\\d(?:\\.\\d{1,9})?)?(?: ?[+-]\\d\\d:?\\d\\d|Z)?)?(?![\\w])\
        |(?<![\\w])0x[0-9A-Fa-f]{1,16}(?![\\w]))\
        |([\\p{L}\\p{M}\\p{N}_]+(?:[-.+/'’][\\p{L}\\p{M}\\p{N}_]+)*)\
        |[^\\x20-\\x7E\\n\\t…–—“”‘’•→←·×]+
        """)

    /// `text` with every word that is not the app's own replaced, and its punctuation kept. `names`
    /// are the words that name something here: one inside a longer word gives that word away.
    func filtered(_ text: String, names: Set<String> = []) -> String {
        let source = text as NSString
        var out = "", at = 0
        for match in Self.token.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            out += source.substring(with: NSRange(location: at, length: match.range.location - at))
            let found = source.substring(with: match.range)
            at = match.range.location + match.range.length
            if match.range(at: 1).location != NSNotFound { out += found } else { out += match.range(at: 2).location != NSNotFound ? verdict(found, names) : "?" }
        }
        return out + source.substring(from: at)
    }

    private func verdict(_ run: String, _ names: Set<String>) -> String {
        if survives(run, names) { return run }
        if run.allSatisfy({ $0.isNumber || "-./+".contains($0) }) { return "<number>" }
        let ending = (run as NSString).pathExtension.lowercased()
        let kind = run.contains("/") ? "<path>" : Self.extensions.contains(ending) ? "<file>" : run.count < 16 ? "<word>" : run.count < 64 ? "<word-16+>" : "<word-64+>"
        return Self.extensions.contains(ending) && ending != run.lowercased() ? kind + "." + ending : kind
    }

    /// Whether `run`, words joined by `-`, `_`, `.`, `/` and the like, may stay. One foreign part
    /// takes the whole run, or half a company's name would be left.
    func survives(_ run: String, _ names: Set<String> = []) -> Bool {
        let lower = run.lowercased()
        if words.contains(lower) || [Self.label, Self.machineType, Self.modelID].contains(where: { Self.matches($0, run) }) { return true }
        if run.allSatisfy({ $0.isNumber || "-./+".contains($0) }) { return Self.isNumber(run) }
        // `billing.ts` and `billing/tax` are the user's, however ordinary their words. The app's own
        // files and folders are in the list whole.
        if run.contains("/") { return false }
        if run.contains(".") {
            let parts = run.split(separator: "."), last = parts.last.map { $0.lowercased() } ?? ""
            if Self.matches(Self.shapes, run) { return true }
            guard Self.matches(Self.version, run) || ["dylib", "framework", "app"].contains(last)
                    || (run.first!.isUppercase && !Self.extensions.contains(last)) else { return false }
        }
        return run.split(whereSeparator: { "-_.+".contains($0) }).allSatisfy { knows(String($0), names) }
    }

    private static let label = try! NSRegularExpression(pattern: "^(?:(?:project|host|account|pool|worktree)-(?:\\d+|\\?)(?:-\(taskSuffix))?|id-[0-9a-f]{6})$")
    /// The random end of a task's id. A longer one with no digit could be a word.
    static let taskSuffix = #"(?:[a-z0-9]{1,3}|(?=[a-z]*\d)[a-z0-9]{4,6})(?:\.\d{1,3})*"#
    private static let version = try! NSRegularExpression(pattern: #"^(?:[A-Za-z]+-)?v?\d{1,5}(?:\.\d{1,5}){1,3}(?:-[a-z]+(?:\.?\d{1,3})?)?$"#)
    /// `gpt-5.1-codex-max`. Only the makers' words: a model of the user's own can be named for anyone.
    static let model = #"(?:claude|gpt|gemini|grok|codex|o\d)(?:-(?:opus|sonnet|haiku|fable|codex|code|mini|max|pro|flash|lite|preview|thinking|nano|spark|latest|fast|turbo|oss|high|medium|low|xhigh|exp|image|audio|chat|instant|build|heavy|\d{1,8}(?:\.\d+)?[a-z]?))+"#
    private static let modelID = try! NSRegularExpression(pattern: "(?i)^\(model)$")
    /// `c7a.large`, `e2-standard-4`: what a cloud sells, not what anyone named.
    private static let machineType = try! NSRegularExpression(pattern: #"^[a-z]\d{1,2}[a-z]{0,3}(?:\.(?:\d{0,2}x?large|nano|micro|small|medium|metal)|-(?:standard|highmem|highcpu|micro|small|medium)(?:-\d{1,3})?)$"#)
    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool { regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }

    private static let shapes = try! NSRegularExpression(pattern: """
        ^(?:\\d{1,9}(?:\\.\\d{1,9})?(?:ns|us|ms|s|m|h|d|b|kb|mb|gb|tb|kib|mib|gib|k|x|px|pt|st|nd|rd|th|am|pm)\
        |\\d{2}[A-Z]\\d{1,5}[a-z]?\
        |[A-Za-z]\\d{1,3})$
        """)
    /// `slot3`, `round12`, `v2`.
    private static let numbered = try! NSRegularExpression(pattern: "^[A-Za-z]+\\d{1,3}$")
    private static let piece = try! NSRegularExpression(pattern: "[A-Z]+(?![a-z])|[A-Z]?[a-z]+|\\d+|[^A-Za-z\\d]+")

    private func knows(_ word: String, _ names: Set<String>) -> Bool {
        let lower = word.lowercased()
        if words.contains(lower) || Self.extensions.contains(lower) { return true }
        guard word.unicodeScalars.allSatisfy(\.isASCII) || word.contains(where: { "'’".contains($0) }) else { return false }
        if let mark = word.firstIndex(where: { "'’".contains($0) }) {
            return ["t", "s", "re", "ve", "ll", "d", "m"].contains(lower[lower.index(after: mark)...]) && knows(String(word[..<mark]), names)
        }
        if word.allSatisfy(\.isNumber) { return word.count <= 4 }
        if word.count == 1 { return true }
        // `12ms`, macOS's `25F80`, and `M5`.
        if word.count < 12, Self.matches(Self.shapes, word) { return true }
        if Self.matches(Self.numbered, word), words.contains(String(lower.prefix { !$0.isNumber })) { return true }
        let pieces = Self.piece.matches(in: word, range: NSRange(word.startIndex..., in: word)).map { (word as NSString).substring(with: $0.range).lowercased() }
        return pieces.count > 1 && pieces.allSatisfy { (words.contains($0) && !names.contains($0)) || ($0.count < 4 && $0.allSatisfy(\.isNumber)) }
    }

    /// A count, a size, a ratio, a version, a date or a time in either of Unix's two forms. Not the
    /// longer ones: an account at a cloud, a card and a telephone are numbers too.
    private static func isNumber(_ run: String) -> Bool {
        guard run.unicodeScalars.allSatisfy(\.isASCII) else { return false }
        if let value = Int(run), run.first!.isNumber {
            return run.count <= 9 || (run.count == 10 && (1_000_000_000..<2_200_000_000).contains(value)) || (run.count == 13 && (1_000_000_000_000..<2_200_000_000_000).contains(value))
        }
        return matches(quantity, run)
    }
    private static let quantity = try! NSRegularExpression(pattern: #"^(?:\d{1,10}\.\d{1,9}|\d{1,5}(?:\.\d{1,5}){2,3}|\d{1,9}(?:/\d{1,9}){1,2}|\d{1,2}-\d{1,2}|\d{4}-\d\d-\d\d)$"#)
}
