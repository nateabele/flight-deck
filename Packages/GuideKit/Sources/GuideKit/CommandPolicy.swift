import Foundation

public enum PolicyDecision: Equatable, Sendable { case allow, deny(String) }

/// The rails every guided agent keeps, workers included: commands a person who cannot read a
/// diff would never knowingly approve. Each deny names the safe way, so the agent changes course
/// instead of retrying the same call.
///
/// The command is split into simple commands (`ShellWords`) and each is judged by its own words.
/// A single regex over the whole line either missed `rm -rf ~;` and `rm -rf "/"`, or read the
/// `-f` of a later `tail -f` as a force-push.
///
/// **`.allow` here means only that nothing matched.** It is no reason to approve a command for somebody;
/// `AutoApproval` decides that.
///
/// This list is deliberately minimal. Plan 6 grows it from each stack's `checks.toml`.
public enum CommandPolicy {
    /// `summary` is the command (Bash) or the path (Edit, Write, Read). The match is
    /// case-insensitive, so `GIT PUSH --FORCE` is no way around it.
    public static func decide(tool: String?, summary: String?) -> PolicyDecision {
        guard let summary, !summary.isEmpty else { return .allow }
        if summary.lowercased().contains("/.ssh/") { return .deny(Reason.ssh) }
        return judge(summary, depth: 0)
    }

    private enum Reason {
        static let force = "Force-pushing is off in guided projects: push a new commit instead."
        static let noVerify = "Skipping hooks is off in guided projects: fix what the hook reports, then commit again without --no-verify."
        static let rm = "Deleting the root or home folder is off in guided projects: delete the specific folder you built instead."
        static let ssh = "SSH keys are off limits in guided projects: ask for a deploy key through `flightdeck need raise --kind handoff` instead."
        static let keychain = "Reading the keychain is off in guided projects: use the project's own secret store, or raise a handoff with `flightdeck need raise --kind handoff`."
        static let pipeToShell = "Piping a download into a shell is off in guided projects: download the script to a file, read it, then run it."
    }

    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh"]
    private static let downloaders: Set<String> = ["curl", "wget"]
    /// Words that run another command; the policy judges the command they run.
    private static let wrappers: Set<String> = ["sudo", "env", "command", "exec", "nice", "nohup", "time"]
    /// Short options of `sudo` that take a separate argument.
    private static let sudoOptionsWithValue: Set<String> = ["-u", "-g", "-h", "-p", "-c", "-d", "-r", "-t"]
    private static let homeForms: Set<String> = ["~", "$home", "${home}"]

    /// `depth` bounds `bash -c '…'` nesting, so a hostile string cannot recurse without end.
    private static func judge(_ text: String, depth: Int) -> PolicyDecision {
        for pipeline in ShellWords.pipelines(text) {
            let commands = pipeline.map { unwrapped($0.map { $0.lowercased() }) }
            for (command, typed) in zip(commands, pipeline) {
                if command.contains("--no-verify") { return .deny(Reason.noVerify) }
                // As typed: on `git commit`, `-S` takes a key and `-s` takes nothing.
                if command.first.map(basename) == "git", skipsHooks(Array(typed.suffix(command.count).dropFirst())) { return .deny(Reason.noVerify) }
                if let reason = reasonToDeny(command, depth: depth) { return .deny(reason) }
            }
            if pipesDownloadIntoShell(commands) { return .deny(Reason.pipeToShell) }
        }
        return .allow
    }

    private static func reasonToDeny(_ command: [String], depth: Int) -> String? {
        guard let first = command.first else { return nil }
        let rest = Array(command.dropFirst())
        switch basename(first) {
        case "git":
            return isForcePush(rest) ? Reason.force : nil
        case "rm":
            return removesRootOrHome(rest) ? Reason.rm : nil
        case "security":
            return ["find-generic-password", "dump-keychain"].contains(rest.first ?? "") ? Reason.keychain : nil
        case let shell where shells.contains(shell):
            // `bash -c 'rm -rf ~'` runs the string as a command line of its own.
            guard depth < 3, let c = rest.firstIndex(where: isDashC), c + 1 < rest.count else { return nil }
            if case .deny(let reason) = judge(rest[c + 1], depth: depth + 1) { return reason }
            return nil
        default:
            return nil
        }
    }

    /// Drops `sudo -E`, `env FOO=1`, `nice -n 5` and the like, leaving the command they run.
    private static func unwrapped(_ command: [String]) -> [String] {
        var words = command[...]
        while let first = words.first {
            let name = basename(first)
            if wrappers.contains(name) {
                words = words.dropFirst()
                while let w = words.first, w.hasPrefix("-") || w.contains("=") {
                    words = words.dropFirst()
                    if name == "sudo", sudoOptionsWithValue.contains(w) { words = words.dropFirst() }
                }
            } else if first.contains("="), !first.hasPrefix("-"), !first.hasPrefix("/") {
                words = words.dropFirst()   // a leading FOO=bar assignment
            } else {
                break
            }
        }
        return Array(words)
    }

    private static func basename(_ word: String) -> String {
        word.split(separator: "/").last.map(String.init) ?? word
    }

    private static func isDashC(_ word: String) -> Bool {
        word.hasPrefix("-") && !word.hasPrefix("--") && word.dropFirst().contains("c")
    }

    /// Where git's subcommand is. Global options come before it, and some take a separate value.
    private static func subcommandIndex(_ args: [String]) -> Int {
        var i = 0
        while i < args.count, args[i].hasPrefix("-") {
            i += ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--config-env"].contains(args[i]) ? 2 : 1
        }
        return i
    }

    /// The ways around a project's hooks other than the long flag: `git commit -n`, and
    /// `core.hooksPath` set for one command or for good. Reading that setting is fine.
    private static func skipsHooks(_ args: [String]) -> Bool {
        let key = "core.hookspath"
        let i = subcommandIndex(args)
        if args.prefix(i).contains(where: { $0.lowercased().hasPrefix(key + "=") || $0.lowercased().hasPrefix("--config-env=\(key)=") }) { return true }
        // `-c` was the last word, and its value is missing from the count above.
        guard i < args.count else { return false }
        var rest = args[(i + 1)...]
        switch args[i].lowercased() {
        case "config":
            let words = rest.map { $0.lowercased() }
            guard let at = words.firstIndex(of: key) else { return false }
            return at + 1 < words.count || words[..<at].contains { ["set", "unset", "--unset", "--unset-all", "--add", "--replace-all"].contains($0) }
        case "commit":
            let longWithValue: Set<String> = ["--message", "--file", "--author", "--date", "--template", "--reuse-message", "--reedit-message",
                                              "--fixup", "--squash", "--trailer", "--cleanup", "--pathspec-from-file"]
            while let arg = rest.popFirst() {
                if arg == "--" { return false }
                if longWithValue.contains(arg) { rest = rest.dropFirst(); continue }
                guard arg.hasPrefix("-"), !arg.hasPrefix("--") else { continue }
                // `-anm text` is `-a -n -m text`, and the `n` of `-mn` is the message.
                for (offset, letter) in arg.dropFirst().enumerated() {
                    if letter == "n" { return true }
                    if "mFCct".contains(letter) {
                        if offset == arg.count - 2 { rest = rest.dropFirst() }
                        break
                    }
                    if "uS".contains(letter) { break }
                }
            }
            return false
        default:
            return false
        }
    }

    /// `git [-C dir] [-c k=v] push … --force | --force-with-lease | -f | -uf | +refspec`.
    private static func isForcePush(_ args: [String]) -> Bool {
        let i = subcommandIndex(args)
        guard i < args.count, args[i] == "push" else { return false }
        for arg in args[(i + 1)...] {
            if arg == "--force" || arg == "--force-if-includes" || arg.hasPrefix("--force-with-lease") { return true }
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("f") { return true }
            if arg.hasPrefix("+"), arg.count > 1 { return true }   // `+main` forces that ref
        }
        return false
    }

    /// Any target of a recursive `rm` that is the root or the home folder itself. A path under home is fine.
    private static func removesRootOrHome(_ args: [String]) -> Bool {
        var recursive = false
        var targets: [String] = []
        var optionsDone = false
        for arg in args {
            if !optionsDone, arg == "--" { optionsDone = true; continue }
            if !optionsDone, arg.hasPrefix("-"), arg.count > 1 {
                if arg == "--recursive" { recursive = true }
                else if !arg.hasPrefix("--"), arg.dropFirst().contains(where: { $0 == "r" }) { recursive = true }
            } else {
                targets.append(arg)
            }
        }
        guard recursive else { return false }
        return targets.contains { target in
            var t = target
            if t.hasSuffix("/*") { t.removeLast(2) }
            while t.hasSuffix("/") { t.removeLast() }
            // "/" trims to "" (the root); an originally empty word is not a target at all.
            return !target.isEmpty && (t.isEmpty || homeForms.contains(t))
        }
    }

    /// A downloader anywhere before a shell in one pipeline, however many commands sit between.
    private static func pipesDownloadIntoShell(_ commands: [[String]]) -> Bool {
        guard let download = commands.firstIndex(where: { downloaders.contains(basename($0.first ?? "")) }) else { return false }
        return commands[(download + 1)...].contains { shells.contains(basename($0.first ?? "")) }
    }
}
