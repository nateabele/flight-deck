import Darwin
import Foundation

/// Helpers that outlived their app. Those from before the fix that gave their pipes close-on-exec
/// did: the app's tabs inherited the pipes, so a quit or a crash did not end them. Each still answers
/// at its old address, for an app that is gone, and writes the journal of a tab that now has another
/// helper.
enum PeerOrphans {
    static let defaultSocketDirectory = "/tmp/cc-socks"

    struct Helper: Equatable {
        var pid: pid_t, parent: pid_t, uid: uid_t, name: String, started: UInt64, argv: [String]
    }
    enum Verdict: Equatable { case stop, leave(String) }

    /// Stops only what is certainly this app's: this user's helper, whose parent is gone, for a tab in
    /// this app's own state folder, with its socket in this app's own socket folder. Another copy of
    /// the app, a test, or a helper whose app lives has at least one of these different.
    static func verdict(on helper: Helper, stateDirectory: URL, socketDirectory: String) -> Verdict {
        guard helper.name == "flightdeck-peer" else { return .leave("its name is not a helper's") }
        guard helper.uid == getuid() else { return .leave("it runs as another user") }
        guard helper.parent == 1 else { return .leave("its parent, pid \(helper.parent), lives") }
        // In pairs, as the helper reads them: a tab's title can look like a flag.
        let words = Array(helper.argv.dropFirst())
        guard words.first == "serve", words.count % 2 == 1 else { return .leave("its arguments are not a helper's") }
        var values: [String: String] = [:]
        for index in stride(from: 1, to: words.count, by: 2) { values[words[index]] = words[index + 1] }
        let state = URL(fileURLWithPath: values["--state-dir"] ?? "/").standardizedFileURL
        guard state.deletingLastPathComponent().path == stateDirectory.standardizedFileURL.path,
              UUID(uuidString: state.lastPathComponent) != nil else { return .leave("its state folder is not this app's") }
        guard (values["--socket-dir"] ?? defaultSocketDirectory) == socketDirectory else {
            return .leave("its socket folder is not this app's")
        }
        return .stop
    }

    /// Returns when every helper it stopped has ended.
    static func sweep(stateDirectory: URL, socketDirectory: String, log: @escaping @Sendable (String) -> Void) async {
        var stopped: [Helper] = []
        for helper in running() where helper.parent != getpid() {
            switch verdict(on: helper, stateDirectory: stateDirectory, socketDirectory: socketDirectory) {
            case .leave(let reason): log("left a peer helper alone, pid \(helper.pid): \(reason)")
            case .stop: if signal(helper, SIGTERM) { stopped.append(helper) }
            }
        }
        for round in 0..<100 where !stopped.isEmpty {
            try? await Task.sleep(for: .milliseconds(50))
            for helper in stopped where !isRunning(helper) {
                log("stopped a peer helper whose app was gone, pid \(helper.pid)")
            }
            stopped.removeAll { !isRunning($0) }
            // It has had 3 s, and must not go on writing a journal that gets another helper now.
            if round == 60 { for helper in stopped { _ = signal(helper, SIGKILL) } }
        }
        for helper in stopped { log("could not stop a peer helper whose app is gone, pid \(helper.pid)") }
    }

    /// Signals a process only while it is still the one that was judged; a pid can be in use again.
    private static func signal(_ helper: Helper, _ number: Int32) -> Bool {
        isRunning(helper) && kill(helper.pid, number) == 0
    }
    private static func isRunning(_ helper: Helper) -> Bool {
        processes(KERN_PROC_PID, helper.pid).contains { $0.pid == helper.pid && $0.started == helper.started && $0.parent == helper.parent }
    }
    private static func running() -> [Helper] {
        processes(KERN_PROC_UID, Int32(bitPattern: getuid())).filter { $0.name == "flightdeck-peer" }.compactMap { helper in
            // Nil once it has ended.
            guard let argv = ProcessArguments.argv(of: helper.pid) else { return nil }
            var helper = helper
            helper.argv = argv
            return helper
        }
    }
    /// Everything but the arguments. A zombie has ended.
    private static func processes(_ kind: Int32, _ argument: Int32) -> [Helper] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, kind, argument], size = 0
        let one = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        size += 32 * one  // some may start between the two calls
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / one)
        guard sysctl(&mib, 4, &list, &size, nil, 0) == 0 else { return [] }
        return list.prefix(size / one).filter { Int32($0.kp_proc.p_stat) != SZOMB }.map { info in
            let start = info.kp_proc.p_starttime
            let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return Helper(pid: info.kp_proc.p_pid, parent: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid, name: name,
                          started: UInt64(start.tv_sec) * 1_000_000 + UInt64(start.tv_usec), argv: [])
        }
    }
}
