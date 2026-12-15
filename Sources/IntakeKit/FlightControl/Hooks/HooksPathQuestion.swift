import Foundation

/// Asks the user's login shell what git's `core.hooksPath` is. An app that Finder started does not see
/// what a profile sets, such as GIT_CONFIG_GLOBAL, and so may read another git config than the user's.
public enum HooksPathQuestion {
    /// `/bin/sh` does the asking, so that only one line is in the user's shell's own language, and it is
    /// the same in sh, bash, zsh and fish. A profile may print anything, before and after: the answer is
    /// what stands between two lines that nothing else can print.
    private static let script = """
    printf '\\n%s\\n' "$FLIGHT_DECK_ASK_TOKEN"
    git -C "$FLIGHT_DECK_ASK_DIR" rev-parse --git-dir >/dev/null 2>&1 || exit 1
    git -C "$FLIGHT_DECK_ASK_DIR" config --get-all core.hooksPath 2>/dev/null
    printf '%s %s\\n' "$FLIGHT_DECK_ASK_TOKEN" $?
    """

    /// Each value that git sees in `folder`; nil when there is no answer in time.
    public static func loginShell(_ shell: String, environment: [String: String], at folder: URL, seconds: Double = 5) -> [String]? {
        var name = Array("\(NSTemporaryDirectory())flight-deck-ask.XXXXXX".utf8CString)
        let fd = mkstemp(&name)
        guard fd >= 0 else { return nil }
        unlink(name)
        // A file, not a pipe: what a profile leaves running can hold a pipe open for good.
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let token = "flight-deck-\(UUID().uuidString)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lc", #"/bin/sh -c "$FLIGHT_DECK_ASK""#]
        process.environment = environment.filter { !["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"].contains($0.key) }
            .merging(["FLIGHT_DECK_ASK": script, "FLIGHT_DECK_ASK_TOKEN": token, "FLIGHT_DECK_ASK_DIR": folder.path]) { $1 }
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        guard (try? process.run()) != nil else { return nil }
        if exited.wait(timeout: .now() + seconds) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 0.2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            return nil
        }
        guard (try? out.seek(toOffset: 0)) != nil, let data = try? out.readToEnd() else { return nil }
        return answer(String(decoding: data, as: UTF8.self), token)
    }

    private static func answer(_ text: String, _ token: String) -> [String]? {
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.lastIndex(of: token),
              let end = lines[start...].firstIndex(where: { $0.hasPrefix(token + " ") }) else { return nil }
        let values = Array(lines[(start + 1)..<end])
        // git config: 0 is found, and 1 is not set.
        switch lines[end] {
        case token + " 0": return values
        case token + " 1" where values.isEmpty: return []
        default: return nil
        }
    }
}
