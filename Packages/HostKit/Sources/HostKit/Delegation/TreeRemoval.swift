import Foundation

extension FileManager {
    /// Deletes a directory tree that a run's own output may have made undeletable, or throws.
    ///
    /// A checkout holds whatever the run wrote, and builds and tests write read-only
    /// directories (a content-addressed bundle cache made 0555 with 0444 files, Go's module
    /// cache, a permissions fixture). Deleting a directory's entries needs write permission on
    /// that directory, so a plain `removeItem` deletes part of the tree, `.git` often among
    /// it, and then fails. Callers that swallowed that failure left a half-deleted slot, and
    /// every later run on it failed in `git worktree add` with "already exists" (exit 128),
    /// eight runs in a row on one host, until someone deleted the directory by hand.
    ///
    /// So a failed delete is retried once after giving the owner `rwx` on every directory in
    /// the tree. Only directories change: a file's own mode never stops its deletion. Symlinks
    /// are not followed, so nothing outside the tree is touched. A tree that still will not go
    /// (another user's files, a mount point) throws, so the caller reports the real cause.
    func removeTree(at url: URL) throws {
        guard (try? attributesOfItem(atPath: url.path)) != nil else { return }   // already gone
        do {
            try removeItem(at: url)
        } catch {
            makeDirectoriesWritable(url)
            try removeItem(at: url)
        }
    }

    /// Depth-first and parent first: a directory without `r` or `x` cannot be listed until it
    /// has been given them, so each one is opened up before its children are read.
    private func makeDirectoriesWritable(_ dir: URL) {
        guard let attributes = try? attributesOfItem(atPath: dir.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return }
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        if mode & 0o700 != 0o700 { try? setAttributes([.posixPermissions: mode | 0o700], ofItemAtPath: dir.path) }
        for name in (try? contentsOfDirectory(atPath: dir.path)) ?? [] {
            makeDirectoriesWritable(dir.appendingPathComponent(name))
        }
    }
}
