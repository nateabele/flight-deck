import Foundation

/// Shared parsing for flag values and message sources that more than one verb takes.
enum CLIInputs {
    static let durationForms = "a number of seconds or a duration like 90s, 2m, 1h, 1m30s"

    /// `--timeout`'s value in whole seconds: a plain integer (seconds) or s/m/h units, which
    /// may be compounded (`1m30s`). Each unit appears once, largest first. Nil when `raw`
    /// is neither; the caller owns the error text and any range check.
    static func seconds(_ raw: String) -> Int? {
        if let plain = Int(raw) { return plain }
        let units: [Character: (rank: Int, scale: Int)] = ["h": (2, 3600), "m": (1, 60), "s": (0, 1)]
        var total = 0, digits = "", last = Int.max
        for ch in raw {
            if ch.isASCII, ch.isNumber { digits.append(ch); continue }
            guard let n = Int(digits), let unit = units[ch], unit.rank < last else { return nil }
            let (span, mul) = n.multipliedReportingOverflow(by: unit.scale)
            let (sum, add) = total.addingReportingOverflow(span)
            if mul || add { return nil }
            total = sum
            digits = ""
            last = unit.rank
        }
        return digits.isEmpty && last != Int.max ? total : nil
    }

    /// Where `--file PATH` and a `-` operand get their text. Injected so tests need no
    /// real stdin.
    struct MessageSource {
        var readFile: (String) throws -> String
        var readStdin: () throws -> String

        static let live = MessageSource(
            readFile: { path in
                do { return try String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) }
                catch { throw CLIUsageError("--file: cannot read \(path)") }
            },
            readStdin: { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) })

        /// The one message for a call: the inline operand (`-` meaning stdin, unless it came
        /// after `--`, where it is literal text) or `--file`, never both. One trailing newline
        /// is stripped from file/stdin text. `verb` names the command in errors.
        func resolve(inline: String?, literal: Bool = false, file: String?, verb: String) throws -> String {
            let text: String
            switch (inline, file) {
            case (nil, nil): throw CLIUsageError("\(verb): missing message (give TEXT, - for stdin, or --file PATH)")
            case (.some, .some): throw CLIUsageError("\(verb): give the message as TEXT or --file PATH, not both")
            case ("-"?, nil) where !literal: text = try readStdin()
            case (let inline?, nil): return inline
            case (nil, "-"?): text = try readStdin()
            case (nil, let path?): text = try readFile(path)
            }
            // "\r\n" is a single Character, so one dropLast() strips either line ending whole.
            return text.last?.isNewline == true ? String(text.dropLast()) : text
        }
    }
}
