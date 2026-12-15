import Foundation

/// What an agent may do in a guided project with nobody asked.
///
/// **A list of what is safe, and not of what is not.** `CommandPolicy` names the commands worth
/// refusing with a reason. Its silence was once taken for a yes, and `(rm -rf ~)`, `find ~ -delete` and
/// `git push --mirror` were all approved by it. Here a command has to be plain (`PlainShell`), run only
/// programs and options listed in `Programs`, and stay inside the project (`ProjectBounds`). Anything
/// else is `.ask`: the dialog stays up for the person, so a gap in these lists costs a click.
public struct AutoApproval: Sendable {
    public enum Verdict: Equatable, Sendable { case allow, ask }

    private let bounds: ProjectBounds

    /// `projectRoot` is the project folder of the tab, or its worktree. `readable` folders may be read and
    /// not written. Nil when the project holds the home folder: then nothing is outside it, and every
    /// dialog is the person's.
    public init?(projectRoot: String, home: String = NSHomeDirectory(), temporary: [String] = Self.temporaryFolders, readable: [String] = []) {
        guard let bounds = ProjectBounds(root: projectRoot, home: home, temporary: temporary, readable: readable) else { return nil }
        self.bounds = bounds
    }

    public static var temporaryFolders: [String] { ["/tmp", NSTemporaryDirectory()] }

    public static func judge(command: String, cwd: String, projectRoot: String, home: String,
                             temporary: [String] = Self.temporaryFolders) -> Verdict {
        AutoApproval(projectRoot: projectRoot, home: home, temporary: temporary)?.judge(command: command, from: cwd) ?? .ask
    }

    // MARK: Files

    public func judge(path: String, from cwd: String, writing: Bool) -> Verdict {
        bounds.permits(path, from: cwd, reading: !writing) ? .allow : .ask
    }

    /// A name pattern that a tool, not a shell, will expand. `{a,b}` is taken apart, since `{.env,x}` is
    /// after `.env`. One inside another is not.
    public func judge(pattern: String, from cwd: String) -> Verdict {
        // `!dist/**` only leaves files out.
        if pattern.hasPrefix("!") { return .allow }
        guard let patterns = Self.alternatives(in: pattern) else { return .ask }
        return patterns.allSatisfy { bounds.permits(pattern: $0, from: cwd, onDisk: false) } ? .allow : .ask
    }

    /// A search through the text of every file under `path`.
    public func judge(searching path: String, from cwd: String) -> Verdict {
        bounds.permits(path, from: cwd) && !bounds.holdsSecrets(path, from: cwd, hidden: true) ? .allow : .ask
    }

    static func alternatives(in pattern: String) -> [String]? {
        guard let open = pattern.firstIndex(of: "{") else { return pattern.contains("}") ? nil : [pattern] }
        guard let close = pattern[open...].firstIndex(of: "}") else { return nil }
        let inside = pattern[pattern.index(after: open)..<close]
        guard !inside.contains("{"), let rest = alternatives(in: String(pattern[pattern.index(after: close)...])) else { return nil }
        let expanded = inside.split(separator: ",", omittingEmptySubsequences: false).flatMap { choice in
            rest.map { String(pattern[..<open]) + choice + $0 }
        }
        return expanded.count <= 64 ? expanded : nil
    }

    // MARK: Commands

    public func judge(command: String, from cwd: String) -> Verdict {
        guard let start = bounds.workingDirectory(cwd), let steps = PlainShell.parse(command) else { return .ask }
        // Every directory the line may have reached by now. `cd build; rm -rf x` runs in either place,
        // because nothing checked that the `cd` worked.
        var here: Set<String> = [start], reached = here, mayBeSkipped = false
        for step in steps {
            if step.joint == .then { here = reached; mayBeSkipped = false }
            // After one `||`, what ran and what did not is anybody's guess until the next `;`.
            if step.joint == .or { here = reached; mayBeSkipped = true }
            if step.pipeline.count == 1, let command = step.pipeline.first, command.words.first?.text == "cd" {
                guard command.redirects.isEmpty, command.words.count == 2, !command.words[1].isGlob, !command.words[1].text.hasPrefix("-") else { return .ask }
                var next: Set<String> = []
                for directory in here {
                    guard let target = bounds.directory(command.words[1].text, from: directory) else { return .ask }
                    next.insert(target)
                }
                reached.formUnion(next)
                here = mayBeSkipped ? reached : next
                continue
            }
            for (position, command) in step.pipeline.enumerated() {
                guard here.allSatisfy({ isSafe(command, in: $0, isPiped: position > 0) }) else { return .ask }
            }
        }
        return .allow
    }

    /// Set for one command, and read by the tools it is for. Names that decide what gets loaded or run
    /// (`PATH`, `NODE_OPTIONS`, `GIT_SSH_COMMAND`, `npm_config_*`) are not on it.
    private static let harmlessVariables: Set<String> = [
        "CI", "NODE_ENV", "FORCE_COLOR", "NO_COLOR", "PORT", "TZ", "LANG", "LC_ALL", "LOG_LEVEL", "NEXT_TELEMETRY_DISABLED",
        "ASTRO_TELEMETRY_DISABLED", "EXPO_NO_TELEMETRY", "PYTHONUNBUFFERED", "PYTHONDONTWRITEBYTECODE",
    ]

    private func isSafe(_ command: PlainShell.Command, in directory: String, isPiped: Bool) -> Bool {
        for file in command.redirects where file.text != "/dev/null" {
            guard !file.isGlob, bounds.permits(file.text, from: directory) else { return false }
        }
        let variables = command.words.prefix { $0.assigns != nil }
        guard variables.allSatisfy({ Self.harmlessVariables.contains($0.assigns ?? "") && !$0.isGlob }) else { return false }
        let words = Array(command.words.dropFirst(variables.count))
        guard let program = words.first, !program.isGlob,
              // What comes down a pipe into an interpreter is a program nobody has read.
              !isPiped || Programs.filters.contains(program.text) else { return false }
        return Programs.allow(program.text, Call(arguments: Array(words.dropFirst()), directory: directory, isPiped: isPiped, bounds: bounds))
    }
}

/// One program's arguments, and where it runs.
struct Call {
    var arguments: [PlainShell.Word]
    var directory: String
    let isPiped: Bool
    let bounds: ProjectBounds
    /// For a program that runs what it is given, or what it finds there: a temp folder will not do, since
    /// other programs write there too.
    var isProjectOnly = false

    func with(_ arguments: some Sequence<PlainShell.Word>, in directory: String? = nil) -> Call {
        Call(arguments: Array(arguments), directory: directory ?? self.directory, isPiped: isPiped, bounds: bounds, isProjectOnly: isProjectOnly)
    }

    func permits(_ word: PlainShell.Word) -> Bool {
        guard word.isGlob else { return permits(word.text) }
        return bounds.permits(pattern: word.pattern, from: directory, onDisk: true) && permits(ProjectBounds.fixedPart(of: word.pattern))
    }

    func permits(_ path: String) -> Bool {
        isProjectOnly ? bounds.isInProject(path, from: directory) : bounds.permits(path, from: directory)
    }

    func mayRemove(_ word: PlainShell.Word, recursively: Bool) -> Bool {
        guard word.isGlob else { return bounds.mayRemove(word.text, from: directory, recursively: recursively) }
        // `rm *` in the project's own folder takes the project with it.
        return permits(word) && bounds.mayRemove(ProjectBounds.fixedPart(of: word.pattern), from: directory, recursively: true)
    }

    /// The arguments of a program the project wrote: any option, and no path or address that leads out.
    var areLoose: Bool { arguments.allSatisfy(isLoose) }

    private func isLoose(_ word: PlainShell.Word) -> Bool {
        if word.isGlob { return permits(word) }
        var text = word.text
        if text.hasPrefix("-") {
            guard let equals = text.firstIndex(of: "=") else { return !text.contains("/") && !text.contains("~") }
            text = String(text[text.index(after: equals)...])
        }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return true }
        // `out=/Users/x`, `a:/Users/x` and `@/Users/x` carry a path further in.
        let pieces = text.split(whereSeparator: { "=:,".contains($0) }).map { $0.drop { $0 == "@" } }
        return !text.contains("://") && ([text[...]] + pieces).allSatisfy { $0.isEmpty || permits(String($0)) }
    }

    /// The arguments sorted by `options`, or nil when one is not listed or leads out of the project.
    /// With `limit`, everything after that many operands is left in `rest`, unread.
    func sorted(by options: Options, limit: Int = .max) -> Sorted? {
        var result = Sorted(), index = 0
        func value() -> PlainShell.Word? {
            index += 1
            // A glob would come apart into more words than one, and move all those behind it.
            return index < arguments.count && !arguments[index].isGlob ? arguments[index] : nil
        }
        func take(_ word: PlainShell.Word?, for name: String) -> Bool {
            guard let word, !options.paths.contains(name) || permits(word.text) else { return false }
            result.values.append((name, word.text))
            return true
        }
        while index < arguments.count {
            if result.operands.count >= limit { break }
            let word = arguments[index], text = word.text
            if text == "--" { index += 1; result.hasSeparator = true; break }
            guard text.hasPrefix("-"), text.count > 1 else { result.operands.append(word); index += 1; continue }
            guard !word.isGlob else { return nil }
            if options.flags.contains(text) {
                result.flags.insert(text)
            } else if options.takesValue(text) {
                guard take(value(), for: text) else { return nil }
            } else if text.hasPrefix("--") {
                guard let equals = text.firstIndex(of: "="), options.takesValue(String(text[..<equals])),
                      take(.init(String(text[text.index(after: equals)...])), for: String(text[..<equals])) else { return nil }
            } else if options.isNumeric, text.dropFirst().allSatisfy({ ("0"..."9").contains($0) }) {
                // `head -20`
            } else {
                // `-la`, `-am message`, `-n5`
                var letters = text.dropFirst()
                while let letter = letters.popFirst() {
                    let name = "-\(letter)"
                    if options.flags.contains(name) { result.flags.insert(name); continue }
                    guard options.takesValue(name), take(letters.isEmpty ? value() : .init(String(letters)), for: name) else { return nil }
                    break
                }
            }
            index += 1
        }
        result.rest = Array(arguments.dropFirst(index))
        return result
    }

    struct Sorted {
        var flags: Set<String> = []
        var values: [(name: String, text: String)] = []
        var operands: [PlainShell.Word] = []
        /// What followed `--`, or the limit.
        var rest: [PlainShell.Word] = []
        var hasSeparator = false
        var all: [PlainShell.Word] { operands + rest }
        func has(_ names: String...) -> Bool { names.contains { name in flags.contains(name) || values.contains { $0.name == name } } }
    }
}

/// The options a program may be given. Any other sends the command to the person, so a new or a
/// shortened one (`--forc`) is never read as harmless.
struct Options: Sendable {
    let flags: Set<String>, text: Set<String>, paths: Set<String>
    let isNumeric: Bool

    /// Names separated by spaces: those that stand alone, those followed by a value, and those whose
    /// value is a file. One that is both (`--color`, `--color=auto`) goes in both.
    init(_ flags: String = "", text: String = "", paths: String = "", isNumeric: Bool = false) {
        func set(_ names: String) -> Set<String> { Set(names.split(separator: " ").map(String.init)) }
        self.flags = set(flags)
        self.text = set(text)
        self.paths = set(paths)
        self.isNumeric = isNumeric
    }

    func takesValue(_ name: String) -> Bool { text.contains(name) || paths.contains(name) }
}
