import Darwin
import Foundation

/// A git of an app that quit can go on: its commit waits for a hook of the project, and the hook writes into the
/// folder that the next app is about to use.
enum OrphanedGit {
    /// Whether a git works in `folder` or below it that no agent or person started: one with no parent any more,
    /// or one of this app's own that it stopped waiting for.
    static func isIn(_ folder: String) -> Bool {
        guard let folder = CheckoutPath.real(folder) else { return false }
        let all = ProcessTree().snapshot()
        return all.children(of: 1).union(all.children(of: getpid())).contains { pid in
            guard all.comm(of: pid) == "git", let at = workingDirectory(of: pid) else { return false }
            return at == folder || at.hasPrefix(folder + "/")
        }
    }

    private static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            raw.baseAddress.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) }
        }
    }
}
