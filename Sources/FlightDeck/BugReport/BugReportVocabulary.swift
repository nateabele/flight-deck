import Foundation
import IntakeKit

/// What Flight Deck can write itself, and the filter that lets nothing else into a report.
///
/// A pattern finds the secrets someone thought of; each review found more that nobody had. This is
/// the other way round: a log line is a sentence of the app's with a few values filled in, so what is
/// not the app's sentence must show that it is a number, a time, an id or a label, or go.
///
/// **Sentences, not words.** The list was once every word of the app's, 15,000 of them, and a client's
/// sentence made of ordinary words came through it whole. An ordinary word stays now only where the
/// sources have it: in its sentence. On its own only small words stay, what errors are made of, and the
/// names of tools. The list is made from the sources at build time (`scripts/bug-report-vocabulary.py`,
/// which says what each kind of entry is).
struct BugReportVocabulary: Sendable {
    /// What stays anywhere; the values of fields; names from the sources that are no ordinary words;
    /// the names of fields; files, folders and hosts of the app's.
    private let words: Set<String>, values: Set<String>, names: Set<String>, fields: Set<String>, places: Set<String>
    /// The parts of every name, for the functions in a crash.
    private let symbols: Set<String>
    private let sentences: Sentences

    /// `list` as the script writes it.
    init(list: String) {
        var kinds: [Substring: [Substring]] = [:]
        for line in list.split(separator: "\n") where line.dropFirst().first == "\t" { kinds[line.prefix(1), default: []].append(line.dropFirst(2)) }
        func set(_ kind: Substring) -> Set<String> { Set((kinds[kind] ?? []).map { $0.lowercased() }) }
        words = set("w"); values = set("c"); names = set("i"); fields = set("k"); places = set("r")
        symbols = Set(((kinds["i"] ?? []) + (kinds["s"] ?? [])).flatMap { Self.pieces(String($0)) })
        sentences = Sentences((kinds["t"] ?? []).map { (String($0), false) } + (kinds["e"] ?? []).map { (String($0), true) })
    }

    static var file: URL? { Bundle(for: SessionStore.self).url(forResource: "bug-report-vocabulary", withExtension: "txt") }
    /// A build without its list knows no word, so its reports say too little rather than too much.
    static let shared = BugReportVocabulary(list: file.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "")

    /// The product's and the agents' names are in every report, so in one they tell nothing. A
    /// project folder called `claude`, or a person called Claude, must not rename every agent.
    static let ownNames: Set<String> = ["claude", "codex", "gemini", "grok", "opencode", "flightdeck", "openai", "anthropic"]

    /// What kind of file it was is a fact about the bug, whatever its name.
    static let extensions = Set("""
        bash c cfg conf cpp crash cs css csv db dmg docx env erl ex exs fish gif go gz h hcl hpp html ini ipynb ips java jpeg jpg js json jsonl jsx key kt lock log lua m md
        mjs mm mov mp3 mp4 patch pdf pem php plist png pptx py rb rs scss sh sock sql sqlite strings svelte svg swift tar tf toml ts tsv tsx txt vue wav xcodeproj xlsx xml yaml
        yml zip zsh
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    // MARK: Marks

    /// Redacted text the filter must not judge again stands between these two, which no text from
    /// outside keeps (`BugReportRedactor.plain`).
    static let open = "\u{E000}", close = "\u{E001}"
    /// A sentence of the app's stands between these. Names are still looked for inside.
    static let known = "\u{E002}", unknown = "\u{E003}"
    /// Where a terminal's code was taken out: the edge of a word, until the rules have run once.
    static let edge = "\u{E004}"

    /// `line` with the marks around what is the app's own in it.
    func marked(_ line: String) -> String { sentences.mark(line) }
    /// The parts of `line` that are an error's known sentences, and the values inside them.
    func errors(in line: String) -> [String] { sentences.errors(in: line) }

    // MARK: The filter

    /// What stays as it is (redacted text, a time, an address in memory), the marks of a sentence, a run
    /// of words, then what is neither a word nor common punctuation.
    private static let token = try! NSRegularExpression(pattern: """
        (\u{E000}[^\u{E000}\u{E001}]*\u{E001}\
        |(?<![\\w])\\d{4}-\\d\\d-\\d\\d(?:[T ]\\d\\d:\\d\\d(?::\\d\\d(?:\\.\\d{1,9})?)?(?: ?[+-]\\d\\d:?\\d\\d|Z)?)?(?![\\w])\
        |(?<![\\w])0x[0-9A-Fa-f]{1,16}(?![\\w]))\
        |([\\p{L}\\p{M}\\p{N}_]+(?:[-.+/'’][\\p{L}\\p{M}\\p{N}_]+)*)\
        |([\u{E002}\u{E003}])\
        |[^\\x20-\\x7E\\n\\t…–—“”‘’•→←·×\u{E000}-\u{E004}]+
        """)

    /// `text` with every word that is not the app's own replaced, and its punctuation kept. `names` are
    /// the words that name something here: one inside a longer word gives that word away. `isValue` for
    /// a field that holds one of a fixed set of words and nothing else.
    func filtered(_ text: String, names: Set<String> = [], isValue: Bool = false) -> String {
        let source = text as NSString
        var out = "", at = 0, isKnown = false
        for match in Self.token.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            out += source.substring(with: NSRange(location: at, length: match.range.location - at))
            let found = source.substring(with: match.range), end = match.range.location + match.range.length
            at = end
            if match.range(at: 3).location != NSNotFound { isKnown = found == Self.known; continue }
            if isKnown || match.range(at: 1).location != NSNotFound { out += found; continue }
            guard match.range(at: 2).location != NSNotFound else { out += "?"; continue }
            let after = end < source.length ? source.character(at: end) : 0
            if after == 0x3D, fields.contains(found.lowercased()) { out += found } else { out += verdict(found, names, isValue: isValue || Self.isAssigned(source, match.range.location)) }
        }
        return out + source.substring(from: at)
    }

    /// Whether `name=` stands right before, with or without a quote.
    private static func isAssigned(_ text: NSString, _ start: Int) -> Bool {
        for at in stride(from: start - 1, through: max(0, start - 3), by: -1) {
            switch text.character(at: at) {
            case 0x3D: return true
            case 0xE002, 0xE003, 0x22, 0x27: continue
            default: return false
            }
        }
        return false
    }

    private func verdict(_ run: String, _ names: Set<String>, isValue: Bool) -> String {
        if survives(run, names, isValue: isValue) { return run }
        if run.allSatisfy({ $0.isNumber || "-./+".contains($0) }) { return "<number>" }
        let ending = (run as NSString).pathExtension.lowercased()
        let kind = run.contains("/") ? "<path>" : Self.extensions.contains(ending) ? "<file>" : run.count < 16 ? "<word>" : run.count < 64 ? "<word-16+>" : "<word-64+>"
        return Self.extensions.contains(ending) && ending != run.lowercased() ? kind + "." + ending : kind
    }

    /// A file, a folder or a host of the app's, or one of its API's addresses.
    func isPlace(_ run: String) -> Bool { places.contains(run.lowercased()) }

    /// Whether `run`, words joined by `-`, `_`, `.`, `/` and the like, may stay. One foreign part
    /// takes the whole run, or half a company's name would be left.
    func survives(_ run: String, _ names: Set<String> = [], isValue: Bool = false) -> Bool {
        let lower = run.lowercased()
        // Whatever the run is, it does not stay with the name of something here inside it.
        if !names.isEmpty, Self.pieces(run).contains(where: { names.contains($0) || names.contains(String($0.prefix { !$0.isNumber })) }), !words.contains(lower) { return false }
        if words.contains(lower) || Self.ownNames.contains(lower) || self.names.contains(lower) || places.contains(lower) || (isValue && values.contains(lower)) { return true }
        if [Self.label, Self.machineType, Self.modelID].contains(where: { Self.matches($0, run) }) || AgentNames.isOne(run) { return true }
        if run.allSatisfy({ $0.isNumber || "-./+".contains($0) }) { return Self.isNumber(run) }
        // `billing.ts` and `billing/tax` are the user's, however ordinary their words. The app's own
        // files and folders are in the list whole.
        if run.contains("/") { return false }
        if run.contains(".") {
            let last = run.split(separator: ".").last.map { $0.lowercased() } ?? ""
            if Self.matches(Self.shapes, run) { return true }
            guard Self.matches(Self.version, run) || ["dylib", "framework", "app"].contains(last)
                    || (run.first!.isUppercase && !Self.extensions.contains(last)) else { return false }
        }
        return run.split(whereSeparator: { "-_.+".contains($0) }).allSatisfy { knows(String($0), isValue: isValue) }
    }

    private static let label = try! NSRegularExpression(pattern: "^(?:(?:project|host|account|pool|worktree)-(?:\\d+|\\?)(?:-\(taskSuffix))?|id-[0-9a-f]{6})$")
    /// The random end of a task's id. A longer one with no digit could be a word.
    static let taskSuffix = #"(?:[a-z0-9]{1,3}|(?=[a-z]*\d)[a-z0-9]{4,6})(?:\.\d{1,3})*"#
    private static let version = try! NSRegularExpression(pattern: #"^(?:[A-Za-z]+-)?v?\d{1,5}(?:\.\d{1,5}){1,3}(?:-[a-z]+(?:\.?\d{1,3})?)?$"#)
    /// `gpt-5.1-codex-max`. Only the makers' words: a model of the user's own can be named for anyone.
    static let model = #"(?:claude|gpt|gemini|grok|codex|o\d)(?:-(?:opus|sonnet|haiku|fable|codex|code|mini|max|pro|flash|lite|preview|thinking|nano|spark|latest|fast|turbo|oss|high|medium|low|xhigh|exp|image|audio|chat|instant|build|heavy|sol|\d{1,8}(?:\.\d+)?[a-z]?))+"#
    private static let modelID = try! NSRegularExpression(pattern: "(?i)^\(model)$")
    /// `c7a.large`, `e2-standard-4`: what a cloud sells, not what anyone named.
    private static let machineType = try! NSRegularExpression(pattern: #"^[a-z]\d{1,2}[a-z]{0,3}(?:\.(?:\d{0,2}x?large|nano|micro|small|medium|metal)|-(?:standard|highmem|highcpu|micro|small|medium)(?:-\d{1,3})?)$"#)
    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool { regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }

    private static let shapes = try! NSRegularExpression(pattern: """
        ^(?:\\d{1,9}(?:\\.\\d{1,9})?(?:ns|us|ms|s|m|h|d|b|kb|mb|gb|tb|kib|mib|gib|k|x|px|pt|st|nd|rd|th|am|pm)\
        |\\d{2}[A-Z]\\d{1,5}[a-z]?\
        |[A-Za-z]\\d{1,3})$
        """)
    private static let piece = try! NSRegularExpression(pattern: "[A-Z]+(?![a-z])\\d*|[A-Z]?[a-z]+\\d*|\\d+|[^A-Za-z\\d_]+")
    private static func pieces(_ word: String) -> [String] {
        piece.matches(in: word, range: NSRange(word.startIndex..., in: word)).map { (word as NSString).substring(with: $0.range).lowercased() }
    }

    private func knows(_ word: String, isValue: Bool) -> Bool {
        let lower = word.lowercased()
        if words.contains(lower) || Self.ownNames.contains(lower) || names.contains(lower) || Self.extensions.contains(lower) || (isValue && values.contains(lower)) || AgentNames.isOne(word) { return true }
        guard word.unicodeScalars.allSatisfy(\.isASCII) || word.contains(where: { "'’".contains($0) }) else { return false }
        if let mark = word.firstIndex(where: { "'’".contains($0) }) {
            return ["t", "s", "re", "ve", "ll", "d", "m"].contains(lower[lower.index(after: mark)...]) && knows(String(word[..<mark]), isValue: isValue)
        }
        if word.allSatisfy(\.isNumber) { return word.count <= 4 }
        if word.count == 1 { return true }
        // `12ms`, macOS's `25F80`, and `M5`.
        if word.count < 12, Self.matches(Self.shapes, word) { return true }
        // `slot3`, `round12`.
        let letters = lower.prefix { !$0.isNumber }, number = lower.dropFirst(letters.count)
        return !number.isEmpty && number.count <= 3 && number.allSatisfy(\.isNumber) && (words.contains(String(letters)) || (isValue && values.contains(String(letters))))
    }

    /// The name of a function in a crash, if every part of it is in one of the app's or of macOS's.
    func symbol(_ raw: String) -> String {
        var out = ""
        for part in raw.prefix(400).split(omittingEmptySubsequences: false, whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }) {
            let isKnown = Self.pieces(String(part)).allSatisfy { piece in piece.count < 3 || piece.allSatisfy(\.isNumber) || symbols.contains(piece) || words.contains(piece) }
            out += (out.isEmpty ? "" : " ") + (isKnown ? String(part) : "<word>")
        }
        return out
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

/// The app's sentences, each cut at the values filled into it, and where they are in a line.
///
/// A line is rarely one sentence: the reason inside it was made somewhere else, and that one's reason
/// elsewhere again. So each is looked for wherever it may start. It is found by its longest piece, at
/// least two words of it, letter by letter, and the pieces before and after that one count only in
/// their order and near it: a lone ` on ` marks nothing by itself.
private struct Sentences: Sendable {
    private struct Sentence: Sendable {
        var pieces: [[UInt16]]
        /// The piece it is found by, and where in that the first word is.
        var anchor: Int, offset: Int
        var isError: Bool
    }
    private var all: [Sentence] = []
    private var byWords: [[UInt16]: [Int32]] = [:]

    private static let punctuation = CharacterSet.alphanumerics.inverted
    /// The longest value that may stand between two pieces.
    private static let gap = 160

    private static func isLetter(_ unit: UInt16) -> Bool { (65...90).contains(unit) || (97...122).contains(unit) }
    /// Where each word starts and ends.
    private static func words(_ text: [UInt16]) -> [Range<Int>] {
        var out: [Range<Int>] = [], at = 0
        while at < text.count {
            guard isLetter(text[at]) else { at += 1; continue }
            var end = at + 1
            while end < text.count, isLetter(text[end]) { end += 1 }
            out.append(at..<end)
            at = end
        }
        return out
    }

    init(_ sentences: [(text: String, isError: Bool)]) {
        all.reserveCapacity(sentences.count)
        for (text, isError) in sentences {
            // Punctuation stays wherever it is, so a piece is looked for from its first letter to its last.
            let pieces = text.components(separatedBy: "\u{1}").map { Array($0.trimmingCharacters(in: Self.punctuation).utf16) }, counts = pieces.map(Self.words)
            guard let anchor = counts.indices.max(by: { counts[$0].count < counts[$1].count }), counts[anchor].count > 1 else { continue }
            let first = counts[anchor][0], second = counts[anchor][1]
            byWords[Array(pieces[anchor][first]) + [0] + Array(pieces[anchor][second]), default: []].append(Int32(all.count))
            all.append(Sentence(pieces: pieces, anchor: anchor, offset: first.lowerBound, isError: isError))
        }
    }

    /// What of `line` each sentence in it covers.
    private func find(_ text: [UInt16], _ body: (Sentence, [Range<Int>]) -> Void) {
        let words = Self.words(text)
        guard words.count > 1 else { return }
        var isMarked = [Bool](repeating: false, count: text.count), inside = false
        for (index, unit) in text.enumerated() {
            if unit == 0xE000 { inside = true }
            isMarked[index] = inside
            if unit == 0xE001 { inside = false }
        }
        func fits(_ piece: [UInt16], at start: Int) -> Bool {
            let end = start + piece.count
            guard start >= 0, end <= text.count, !piece.isEmpty else { return false }
            for index in piece.indices where text[start + index] != piece[index] || isMarked[start + index] { return false }
            // `file` is not in `profile`; but the `s` of `files` can be a value of its own.
            if Self.isLetter(piece[0]), start > 0, Self.isLetter(text[start - 1]) { return false }
            if Self.isLetter(piece[piece.count - 1]), end < text.count, Self.isLetter(text[end]), text[end] != 115 || (end + 1 < text.count && Self.isLetter(text[end + 1])) { return false }
            return true
        }
        for index in words.indices.dropLast() {
            for candidate in byWords[Array(text[words[index]]) + [0] + Array(text[words[index + 1]])] ?? [] {
                let sentence = all[Int(candidate)], start = words[index].lowerBound - sentence.offset
                guard fits(sentence.pieces[sentence.anchor], at: start) else { continue }
                var found = [start..<start + sentence.pieces[sentence.anchor].count]
                for piece in sentence.pieces[(sentence.anchor + 1)...] where !piece.isEmpty {
                    let from = found.last!.upperBound
                    guard let at = (from...max(from, min(from + Self.gap, text.count))).first(where: { fits(piece, at: $0) }) else { break }
                    found.append(at..<at + piece.count)
                }
                for piece in sentence.pieces[..<sentence.anchor].reversed() where !piece.isEmpty {
                    let to = found[0].lowerBound - piece.count
                    guard to >= 0, let at = (max(0, to - Self.gap)...to).last(where: { fits(piece, at: $0) }) else { break }
                    found.insert(at..<at + piece.count, at: 0)
                }
                body(sentence, found)
            }
        }
    }

    func mark(_ line: String) -> String {
        let text = Array(line.utf16)
        var isKnown = [Bool](repeating: false, count: text.count)
        find(text) { _, found in for range in found { for index in range { isKnown[index] = true } } }
        guard isKnown.contains(true) else { return line }
        var out: [UInt16] = []
        out.reserveCapacity(text.count + 32)
        for index in text.indices {
            if isKnown[index] != (index > 0 && isKnown[index - 1]) { out.append(isKnown[index] ? 0xE002 : 0xE003) }
            out.append(text[index])
        }
        if isKnown.last == true { out.append(0xE003) }
        return String(decoding: out, as: UTF16.self)
    }

    func errors(in line: String) -> [String] {
        let text = Array(line.utf16)
        var spans: [Range<Int>] = []
        find(text) { sentence, found in
            guard sentence.isError else { return }
            // `API Error: 529`: the number after it is most of what it says.
            var end = found.last!.upperBound, number = end
            while number < text.count, number < end + 3, [0x20, 0x23, 0x28, 0x3A].contains(text[number]) { number += 1 }
            let first = number
            while number < text.count, number < first + 5, (0x30...0x39).contains(text[number]) { number += 1 }
            if number > first, number == text.count || !Self.isLetter(text[number]) { end = number }
            spans.append(found[0].lowerBound..<end)
        }
        var out: [Range<Int>] = []
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, span.lowerBound <= last.upperBound { out[out.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound) } else { out.append(span) }
        }
        return out.map { String(decoding: text[$0], as: UTF16.self) }
    }
}
