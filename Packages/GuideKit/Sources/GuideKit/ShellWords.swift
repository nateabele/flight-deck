import Foundation

/// A small shell-ish splitter for `CommandPolicy`. It is not a shell: it knows quotes, backslash
/// escapes, and the operators that end one simple command and start another. That is enough to
/// judge each command by its own words, so a `-f` that belongs to a later `tail -f` is never read
/// as a flag of an earlier `git push`, and `"/"` or `'rm -rf ~'` are seen as the words they are.
enum ShellWords {
    /// One simple command: its words, quotes removed.
    typealias Command = [String]
    /// Commands joined by `|`. A list separator (`;`, `&&`, `||`, `&`, newline) starts a new pipeline.
    typealias Pipeline = [Command]

    static func pipelines(_ input: String) -> [Pipeline] {
        // A backslash-newline continues the command; without this a `--force` on the next line is lost.
        let chars = Array(input.replacingOccurrences(of: "\\\n", with: " "))
        var result: [Pipeline] = []
        var pipeline: Pipeline = []
        var command: Command = []
        var word = ""
        var inWord = false

        func endWord() {
            if inWord { command.append(word) }
            word = ""; inWord = false
        }
        func endCommand() {
            endWord()
            if !command.isEmpty { pipeline.append(command) }
            command = []
        }
        func endPipeline() {
            endCommand()
            if !pipeline.isEmpty { result.append(pipeline) }
            pipeline = []
        }

        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "'":
                inWord = true
                i += 1
                while i < chars.count, chars[i] != "'" { word.append(chars[i]); i += 1 }
            case "\"":
                inWord = true
                i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count, "\"\\$`".contains(chars[i + 1]) { i += 1 }
                    word.append(chars[i]); i += 1
                }
            case "\\":
                inWord = true
                if i + 1 < chars.count { i += 1; word.append(chars[i]) }
            case " ", "\t":
                endWord()
            case ";", "\n":
                endPipeline()
            case "&":
                if i + 1 < chars.count, chars[i + 1] == "&" { i += 1 }
                endPipeline()
            case "|":
                if i + 1 < chars.count, chars[i + 1] == "|" { i += 1; endPipeline() } else { endCommand() }
            default:
                inWord = true
                word.append(c)
            }
            i += 1
        }
        endPipeline()
        return result
    }
}
