import Foundation

/// A command line of plain commands and nothing else, or no answer at all.
///
/// `ShellWords` splits any text and loses what it does not understand, which is right for finding
/// something to refuse and wrong for approving: `echo $(rm -rf ~)` reads there as three harmless
/// words. This one accounts for every character. Whatever it has no rule for, and whatever sh, zsh and
/// fish read differently, makes the whole line `nil`.
struct PlainShell {
    struct Word {
        /// The word with its quotes taken off.
        var text = ""
        /// The same for `glob(3)`: a quoted `*` is escaped, a bare one is not.
        var pattern = ""
        /// Whether the shell would replace it with the names of files.
        var isGlob = false
        /// The name in an unquoted `NAME=value`.
        var assigns: String?

        init() {}
        /// A word that did not come from a shell, or a piece of one.
        init(_ text: String) { self.text = text; pattern = text }
    }

    struct Command {
        var words: [Word] = []
        /// Files named by `<`, `>` and `>>`. `2>&1` names none.
        var redirects: [Word] = []
    }

    /// How a pipeline follows the one before it.
    enum Joint { case and, or, then }

    struct Step {
        let joint: Joint
        let pipeline: [Command]
    }

    static func parse(_ line: String) -> [Step]? {
        var reader = Reader(line)
        return reader.read()
    }

    /// By scalar, not by `Character`: `\r\n` is one `Character`, and so is `;` with an accent on it,
    /// and neither equals the separator the shell sees.
    private struct Reader {
        private let scalars: [Unicode.Scalar]
        private var at = 0
        private var steps: [Step] = [], pipeline: [Command] = [], command = Command()
        private var word: Word?
        private var joint = Joint.then
        private var awaitsTarget = false
        /// After `&&`, `||` and `|`, where a command has to follow.
        private var awaitsCommand = false

        init(_ line: String) { scalars = Array(line.unicodeScalars) }

        private var next: Unicode.Scalar? { at + 1 < scalars.count ? scalars[at + 1] : nil }

        mutating func read() -> [Step]? {
            while at < scalars.count {
                guard step() else { return nil }
                at += 1
            }
            guard endPipeline(then: .then), !awaitsCommand, !steps.isEmpty else { return nil }
            return steps
        }

        private mutating func step() -> Bool {
            let c = scalars[at]
            switch c {
            case " ", "\t": return endWord()
            case "\n":
                // Nothing between two commands, or a line that goes on after `&&`.
                if word == nil, command.words.isEmpty, command.redirects.isEmpty, !awaitsTarget { return true }
                return endPipeline(then: .then)
            case ";": return endPipeline(then: .then, isRequired: true)
            case "&":
                guard next == "&" else { return false }   // in the background, or `&>`
                at += 1
                guard endPipeline(then: .and, isRequired: true) else { return false }
                awaitsCommand = true
            case "|":
                if next == "|" {
                    at += 1
                    guard endPipeline(then: .or, isRequired: true) else { return false }
                } else {
                    guard next != "&", endCommand() else { return false }
                }
                awaitsCommand = true
            case "<", ">": return redirect(c)
            case "'": return singleQuoted()
            case "\"": return doubleQuoted()
            case "\\":
                guard let escaped = next else { return false }
                at += 1
                if escaped == "\n" { return true }
                // fish reads `\x41` and `\n` as the character they name.
                guard !isControl(escaped), !(escaped.isASCII && escaped.properties.isAlphabetic), !("0"..."9").contains(escaped) else { return false }
                add(escaped, isQuoted: true)
            case "$", "`", "(", ")", "{", "}", "!": return false
            case "#": return word != nil && plain(c)
            // zsh: `=ls` is the path of `ls`.
            case "=": return word != nil && equals()
            case "~": return tilde()
            case "*", "?", "[":
                add(c, isQuoted: false)
                word?.isGlob = true
            default: return plain(c)
            }
            return true
        }

        private func isControl(_ c: Unicode.Scalar) -> Bool { c.properties.generalCategory == .control }

        private mutating func plain(_ c: Unicode.Scalar) -> Bool {
            guard !isControl(c) else { return false }
            add(c, isQuoted: false)
            return true
        }

        private mutating func add(_ c: Unicode.Scalar, isQuoted: Bool) {
            if word == nil { word = Word() }
            word?.text.unicodeScalars.append(c)
            if isQuoted, "*?[]\\".unicodeScalars.contains(c) { word?.pattern.unicodeScalars.append("\\") }
            word?.pattern.unicodeScalars.append(c)
            if isQuoted { isBare = false }
        }

        /// Whether nothing in the word so far was quoted, for `NAME=` and the `2` of `2>`.
        private var isBare = true

        private mutating func equals() -> Bool {
            if isBare, word?.assigns == nil, let name = word?.text, name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil { word?.assigns = name }
            return plain("=")
        }

        /// `~` and `~/x` are the home folder. `~root`, `~+` and `~-` are other places.
        private mutating func tilde() -> Bool {
            if word == nil, let next, !" \t\n/;&|<>".unicodeScalars.contains(next) { return false }
            return plain("~")
        }

        private mutating func singleQuoted() -> Bool {
            if word == nil { word = Word() }
            isBare = false
            at += 1
            while at < scalars.count, scalars[at] != "'" {
                guard scalars[at] == "\n" || scalars[at] == "\t" || !isControl(scalars[at]) else { return false }
                add(scalars[at], isQuoted: true)
                at += 1
            }
            // In fish `\'` does not end the string, so the two would disagree on everything after it.
            return at < scalars.count && scalars[at - 1] != "\\"
        }

        private mutating func doubleQuoted() -> Bool {
            if word == nil { word = Word() }
            isBare = false
            at += 1
            while at < scalars.count, scalars[at] != "\"" {
                var c = scalars[at]
                guard c != "$", c != "`", c == "\n" || c == "\t" || !isControl(c) else { return false }
                if c == "\\", let escaped = next {
                    if escaped == "\n" { return false }
                    if "\"\\$`".unicodeScalars.contains(escaped) { at += 1; c = escaped }
                }
                add(c, isQuoted: true)
                at += 1
            }
            return at < scalars.count
        }

        private mutating func redirect(_ c: Unicode.Scalar) -> Bool {
            if c == ">", isBare, let number = word?.text, !number.isEmpty, number.allSatisfy(\.isNumber) {
                guard number == "1" || number == "2" else { return false }
                word = nil
            }
            if c == "<", word?.text.allSatisfy(\.isNumber) ?? false { return false }
            guard endWord(), !awaitsTarget else { return false }
            switch next {
            case ">" where c == ">": at += 1
            case "&" where c == ">":
                // `>&1` and `>&2`, and nothing that names a file.
                at += 2
                guard at < scalars.count, scalars[at] == "1" || scalars[at] == "2",
                      next.map({ " \t\n;&|".unicodeScalars.contains($0) }) ?? true else { return false }
                return true
            case "<", ">", "&", "|", "(": return false
            default: break
            }
            awaitsTarget = true
            return true
        }

        private mutating func endWord() -> Bool {
            defer { word = nil; isBare = true }
            guard let word else { return true }
            if awaitsTarget {
                command.redirects.append(word)
                awaitsTarget = false
            } else {
                command.words.append(word)
            }
            return true
        }

        private mutating func endCommand() -> Bool {
            guard endWord(), !awaitsTarget, !command.words.isEmpty else { return false }
            pipeline.append(command)
            command = Command()
            awaitsCommand = false
            return true
        }

        /// `isRequired` is false at the end of a line, which may be blank.
        private mutating func endPipeline(then joint: Joint, isRequired: Bool = false) -> Bool {
            guard endWord(), !awaitsTarget else { return false }
            if !isRequired, command.words.isEmpty, command.redirects.isEmpty, pipeline.isEmpty { return true }
            guard endCommand() else { return false }
            steps.append(Step(joint: self.joint, pipeline: pipeline))
            pipeline = []
            self.joint = joint
            return true
        }
    }
}
