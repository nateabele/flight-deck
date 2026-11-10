import FleetKit
import Foundation

/// `flightdeck infra seed-key NAME [show|register|rotate|remove] [--yes]`, the GitHub half.
///
/// The app has already made, replaced or deleted this Mac's copy of the key (`infra.seedKey`).
/// What is left touches GitHub, which is outward-facing: every step prints the exact command
/// first and runs only after a yes at the terminal (or `--yes`). With no terminal and no
/// `--yes` nothing runs, and the commands are left for the person to run. The key is always
/// added read-only: there is no path here that passes `--allow-write`.
struct SeedKeySteps {
    let key: WireSeedKey
    let machine: String
    let verb: InfraCommand.SeedKeyVerb
    let yes: Bool
    let hooks: InfraRunnerHooks

    /// The exit status: 0 when everything asked for was done or deliberately left, 1 when a
    /// GitHub step failed.
    func run() -> Int32 {
        describe()
        switch verb {
        case .show:
            if key.publicKey != nil { registerHint() }
            else { hooks.out("no deploy key yet: flightdeck infra seed-key \(machine) register") }
            return 0
        case .register:
            return add()
        case .rotate:
            let removed = key.previousPublicKey.map(delete) ?? 0
            return max(removed, add())
        case .remove:
            hooks.out("removed this Mac's copy; \(machine) now syncs its full history, as without seed")
            return key.previousPublicKey.map(delete) ?? 0
        }
    }

    private func describe() {
        hooks.out("repo: github.com/\(key.repo) (remote \(key.remote), seeds \(key.ref))")
        if let path = key.path {
            hooks.out("key: \(path) (\(key.fingerprint ?? "?"))")
        }
        if let pub = key.publicKey { hooks.out("public key: \(pub)") }
    }

    private var addCommand: [String] {
        ["gh", "repo", "deploy-key", "add", (key.path ?? "") + ".pub", "--repo", key.repo, "--title", key.title]
    }

    private func registerHint() {
        hooks.out("register it on GitHub (read-only):")
        hooks.out("  " + Self.shellLine(addCommand))
        manual()
    }

    private func manual() {
        hooks.out("  or by hand: https://github.com/\(key.repo)/settings/keys → Add deploy key, title \(key.title), paste the public key, leave \"Allow write access\" unchecked")
    }

    private func add() -> Int32 {
        guard key.publicKey != nil else { return 0 }
        hooks.out("next: add it to github.com/\(key.repo) as a read-only deploy key:")
        hooks.out("  " + Self.shellLine(addCommand))
        manual()
        // gh ties keys it adds to its own token: revoking gh's authorization removes them too.
        hooks.out("  (a key gh adds is removed again if gh's GitHub authorization is revoked)")
        guard ask("Add this read-only deploy key to github.com/\(key.repo) now?") else {
            hooks.out("not added; run the command above, or rerun with --yes")
            return 0
        }
        let result = hooks.exec(addCommand)
        if result.status == 0 {
            hooks.out("added. New cloud hosts named \(machine) seed their repo store from \(key.remote)/\(key.ref).")
            return 0
        }
        hooks.err("flightdeck: gh repo deploy-key add failed: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        return 1
    }

    /// Finds the GitHub entry for `publicKey` (by key, never by title alone: a title can be
    /// anyone's), then deletes it after a yes.
    private func delete(_ publicKey: String) -> Int32 {
        let list = ["gh", "repo", "deploy-key", "list", "--repo", key.repo, "--json", "id,key,title"]
        let listed = hooks.exec(list)
        guard listed.status == 0, let data = listed.output.data(using: .utf8),
              let rows = try? JSONDecoder().decode([Row].self, from: data) else {
            hooks.err("flightdeck: could not list github.com/\(key.repo)'s deploy keys: \(listed.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            hooks.out("  delete the old key by hand: https://github.com/\(key.repo)/settings/keys")
            return 1
        }
        let wanted = Self.keyBody(publicKey)
        guard let row = rows.first(where: { Self.keyBody($0.key) == wanted }) else {
            hooks.out("the old key is not registered on github.com/\(key.repo); nothing to delete there")
            return 0
        }
        let command = ["gh", "repo", "deploy-key", "delete", String(row.id), "--repo", key.repo]
        hooks.out("next: delete the old key from github.com/\(key.repo) (\"\(row.title)\"):")
        hooks.out("  " + Self.shellLine(command))
        guard ask("Delete deploy key \"\(row.title)\" from github.com/\(key.repo) now?") else {
            hooks.out("not deleted; run the command above, or rerun with --yes")
            return 0
        }
        let result = hooks.exec(command)
        guard result.status == 0 else {
            hooks.err("flightdeck: gh repo deploy-key delete failed: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            return 1
        }
        hooks.out("deleted the old key from github.com/\(key.repo)")
        return 0
    }

    private func ask(_ question: String) -> Bool { yes || hooks.confirm(question) }

    private struct Row: Decodable {
        let id: Int
        let key: String
        let title: String
    }

    /// `ssh-ed25519 AAAA…`, without the comment: GitHub stores the key without it.
    static func keyBody(_ line: String) -> String {
        line.split(separator: " ").prefix(2).joined(separator: " ")
    }

    static func shellLine(_ argv: [String]) -> String {
        argv.map { word in
            word.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:@,".contains($0) } ? word
                : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    // MARK: - The real terminal and process

    /// A `[y/N]` on the controlling terminal, so piping the CLI's output does not answer it.
    /// No terminal is a no.
    static func confirmOnTerminal(_ question: String) -> Bool {
        guard let tty = FileHandle(forUpdatingAtPath: "/dev/tty") else { return false }
        defer { try? tty.close() }
        tty.write(Data("\(question) [y/N] ".utf8))
        var answer = Data()
        while let byte = try? tty.read(upToCount: 1), let b = byte.first, b != 0x0A { answer.append(b) }
        let text = String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespaces).lowercased()
        return text == "y" || text == "yes"
    }

    /// `argv` through `/usr/bin/env`, so `gh` is found on the caller's `PATH`.
    static func execute(_ argv: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = argv
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (127, "\(argv[0]): \(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
