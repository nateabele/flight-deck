import Foundation

/// The only commands an agent may run with nobody asked, word for word.
///
/// **There is no judging here, and none may be added.** Three rounds tried to tell from a command's text
/// whether it was safe, with a shell parser and a table of every program's options, and each was broken:
/// `uv run <url>` fetches a program, `printf -v` sets a variable, `pytest --cov-report=xml:<path>` writes
/// anywhere. Here a line is approved because it is in the table, so what nobody thought of is asked about.
/// The way to widen this is to contain what a command can do (docs/FOLLOWUPS.md), not a longer table.
struct CommandTemplates {
    /// Output of `git` with these arguments in this folder; nil when it failed.
    typealias Git = @Sendable (_ arguments: [String], _ folder: String) -> String?

    /// What a row needs of the project besides the words.
    private enum Need {
        /// The project's own repository, not one of a folder above it.
        case repository
        /// Nothing changed or new that looks like a secret, since these commit it or print it.
        case noSecrets
        /// A push that goes to `origin`, to the branch's own name, and not to main or master.
        case ownBranch
        case node, python
        /// `npx` downloads and runs what the project does not have.
        case installed(String)
    }

    /// `[x]` may be left out, `a|b` is either, and `x…` is one or more. The words in capitals are slots (`fits`).
    private static let table: [(row: String, needs: [Need])] = [
        ("pwd", []),
        ("ls [-la|-l|-a] [PATH]", []),
        ("mkdir -p PATH", []),
        ("git status [--short]", [.repository]),
        ("git diff [--stat|--staged] [FILE]", [.repository, .noSecrets]),
        ("git log [--oneline]", [.repository]),
        ("git log [--oneline] -n NUMBER", [.repository]),
        ("git branch --show-current", [.repository]),
        ("git add -A", [.repository, .noSecrets]),
        ("git add PATH…", [.repository, .noSecrets]),
        ("git commit -m MESSAGE", [.repository, .noSecrets]),
        ("git checkout -b BRANCH", [.repository]),
        ("git switch -c BRANCH", [.repository]),
        ("git push", [.repository, .ownBranch]),
        ("git push -u origin BRANCH", [.repository, .ownBranch]),
        ("npm|pnpm|yarn|bun install", [.node]),
        ("npm ci", [.node]),
        ("npm|pnpm|yarn|bun test", [.node]),
        ("npm|pnpm|yarn|bun run NAME", [.node]),
        ("npx tsc --noEmit", [.node, .installed("tsc")]),
        ("pnpm exec tsc --noEmit", [.node, .installed("tsc")]),
        ("npx eslint .", [.node, .installed("eslint")]),
        ("npx vitest run", [.node, .installed("vitest")]),
        ("uv sync", [.python]),
        ("uv run pytest [PATH]", [.python]),
        ("pytest [PATH]", []),
    ]

    let bounds: ProjectBounds
    let git: Git
    /// Where the line runs. Nothing in the table changes it.
    let folder: String

    func allow(_ line: String) -> Bool {
        guard bounds.isInProject(folder, from: "/"), let commands = Self.commands(in: line), commands.count <= 5 else { return false }
        // A branch the line makes is the one it is on from then.
        var branch: String?
        return commands.allSatisfy { words in
            defer { if words.count == 4, ["checkout", "switch"].contains(words[1]) { branch = words[3] } }
            return Self.table.contains { row, needs in
                matches(words[...], row.split(separator: " ")[...]) && needs.allSatisfy { isMet($0, by: words, on: branch) }
            }
        }
    }

    // MARK: Words

    /// The words of each command, or nil for a line with anything else in it. A commit message keeps its
    /// quotes, which no other word can have.
    ///
    /// By `allSatisfy` over the scalars first: `\r\n` is one `Character`, and so is a letter with an accent on it.
    private static func commands(in line: String) -> [[String]]? {
        guard line.utf8.count <= 4096, line.unicodeScalars.allSatisfy({ (" "..."~").contains($0) }) else { return nil }
        var rest = line[...], commands: [[String]] = []
        while true {
            if let commit = rest.prefixMatch(of: /git commit -m ("[^"$`\\!]+"|'[^'$`\\!]+')/) {
                commands.append(["git", "commit", "-m", String(commit.1)])
                rest = rest[commit.range.upperBound...]
            } else if let plain = rest.prefixMatch(of: /[A-Za-z0-9_.\/@:=+-]+( [A-Za-z0-9_.\/@:=+-]+)*/) {
                commands.append(plain.0.split(separator: " ").map(String.init))
                rest = rest[plain.range.upperBound...]
            } else {
                return nil
            }
            if rest.isEmpty { return commands }
            guard rest.hasPrefix(" && ") else { return nil }
            rest = rest.dropFirst(4)
        }
    }

    private func matches(_ words: ArraySlice<String>, _ row: ArraySlice<Substring>) -> Bool {
        guard let next = row.first else { return words.isEmpty }
        if next.hasPrefix("[") {
            return matches(words, row.dropFirst()) || matches(words, [next.dropFirst().dropLast()] + row.dropFirst())
        }
        guard let word = words.first else { return false }
        let isLast = next.hasSuffix("…") && words.count > 1
        return fits(word, next.hasSuffix("…") ? next.dropLast() : next) && matches(words.dropFirst(), isLast ? row : row.dropFirst())
    }

    private func fits(_ word: String, _ slot: Substring) -> Bool {
        switch slot {
        // Not starting with `-`, an option, `:`, git's pattern language, `@`, a file of arguments to pytest,
        // or `=`, a program's path to zsh.
        case "PATH": word.wholeMatch(of: /[A-Za-z0-9_.][A-Za-z0-9_.\/@+-]*/) != nil && bounds.isInProject(word, from: folder)
        // One that is there. `git diff main` is about a branch.
        case "FILE": fits(word, "PATH") && FileManager.default.fileExists(atPath: "\(folder)/\(word)")
        case "NAME": word.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9:._-]*/) != nil && isQuietScript(word)
        case "BRANCH": Self.isBranch(word)
        case "NUMBER": word.wholeMatch(of: /[0-9]{1,4}/) != nil
        case "MESSAGE": word.hasPrefix("\"") || word.hasPrefix("'")
        default: slot.split(separator: "|").contains(word[...])
        }
    }

    /// A plain name. `HEAD` is whatever is checked out, and `heads/main` is main.
    private static func isBranch(_ word: String) -> Bool {
        let parts = word.lowercased().components(separatedBy: "/")
        return word.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._\/-]*/) != nil && !word.contains("..") && !word.hasSuffix(".") && word.lowercased() != "head"
            && !["refs", "heads", "tags", "remotes"].contains(parts[0]) && !parts.contains { $0.isEmpty || $0.hasPrefix(".") || $0.hasSuffix(".lock") }
    }

    // MARK: Needs

    private func isMet(_ need: Need, by words: [String], on branch: String?) -> Bool {
        switch need {
        case .repository:
            // Git's own answer: it looks past a `.git` that is not a repository, and up to the next one.
            return git(["rev-parse", "--show-toplevel"], folder).map { bounds.holds(folder: $0.trimmingCharacters(in: .newlines)) } ?? false
        case .noSecrets:
            // Staged, changed and new files alike: in one line, an earlier command may have staged them. Each
            // entry is two letters, a space and a path.
            guard let changes = git(["-c", "core.fsmonitor=false", "status", "--porcelain", "-z", "--untracked-files=all", "--no-renames"], folder) else { return false }
            return !changes.split(separator: "\0").contains { ProjectBounds.names(String($0.dropFirst(3))).contains(where: ProjectBounds.isSecret) }
        case .ownBranch:
            return pushesOwnBranch(words.count > 2 ? words[4] : branch)
        case .node:
            return exists("package.json") && !isInWorkspace && (words[0] == "bun" || words.last != "test" || isQuietScript("test"))
        case .python:
            return exists("pyproject.toml") && !isInWorkspace
        case .installed(let tool):
            return exists("node_modules/.bin/\(tool)") && bounds.permits("node_modules/.bin/\(tool)", from: folder, writing: false)
        }
    }

    private func exists(_ file: String) -> Bool { FileManager.default.fileExists(atPath: "\(folder)/\(file)") }

    /// A script the project has. What it does is the project's business, unless its name says that it sends
    /// something out or throws something away.
    private func isQuietScript(_ name: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: "\(folder)/package.json"),
              let scripts = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["scripts"] as? [String: Any] else { return false }
        return scripts[name] is String && !["deploy", "publish", "release", "eject", "destroy"].contains(where: name.lowercased().contains)
    }

    /// In a workspace, installing and running work on the whole of it, and it is somebody else's project.
    private var isInWorkspace: Bool {
        bounds.foldersAbove.contains { above in
            [("package.json", "workspaces"), ("pnpm-workspace.yaml", ""), ("pyproject.toml", "tool.uv.workspace")].contains { file, mark in
                FileManager.default.contents(atPath: "\(above)/\(file)").map { mark.isEmpty || String(decoding: $0, as: UTF8.self).contains(mark) } ?? false
            }
        }
    }

    /// The configuration decides where a push goes, for a named branch too: with `push.default=upstream`,
    /// `git push origin feat` updates main when that is what `feat` follows.
    private func pushesOwnBranch(_ named: String?) -> Bool {
        guard let listed = git(["config", "--list", "-z"], folder),
              let branch = named ?? git(["symbolic-ref", "--short", "HEAD"], folder)?.trimmingCharacters(in: .newlines) else { return false }
        var settings: [String: String] = [:]
        for entry in listed.split(separator: "\0") {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            settings[String(parts[0])] = parts.count > 1 ? String(parts[1]) : "true"
        }
        return settings["remote.origin.url"] != nil && settings["remote.origin.push"] == nil && settings["remote.origin.mirror"] == nil
            && ["simple", "current"].contains(settings["push.default"] ?? "simple")
            && ["no", "false", "check"].contains(settings["push.recursesubmodules"] ?? settings["submodule.recurse"] ?? "no")
            && ["remote.pushdefault", "branch.\(branch).pushremote", "branch.\(branch).remote"].allSatisfy { settings[$0] ?? "origin" == "origin" }
            && Self.isBranch(branch) && !["main", "master"].contains(branch.lowercased().components(separatedBy: "/").last)
    }
}
