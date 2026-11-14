import Foundation

// The host half of companion repos (`Companions.swift` has the wire-side rules).

/// A companion with its destination resolved.
struct PlannedCompanion {
    let pin: CompanionPin
    let placement: CompanionPlacement
}

extension Workspace {
    /// What distinguishes one set of companions from another for pool sharing: each one's
    /// `(dest, commit)`. The pins' wtKeys and trees follow from the commit.
    static func companionKey(_ ref: SnapshotRef) -> [String] {
        ref.companions.map { "\($0.dest)@\($0.ref.commit)" }.sorted()
    }

    func companionPlan(_ ref: SnapshotRef) throws -> [PlannedCompanion] {
        try ref.companions.map {
            PlannedCompanion(pin: $0, placement: try CompanionDest.place($0.dest, worktreeName: ref.worktreeName))
        }
    }

    /// `/<dest>/` for each companion placed inside the main tree, for the slot's
    /// `flightdeck-excludes`: written before the main `clean` so that neither it, nor the
    /// result's `add -A` (which would record the nested repo as an embedded gitlink and report
    /// a change every run), nor the end-of-run status ever sees the companion.
    static func inTreeExcludes(_ plan: [PlannedCompanion]) -> [String] {
        plan.compactMap { item in
            guard case .inTree(let parts) = item.placement else { return nil }
            // A dest is a literal path, not a pattern.
            let literal = parts.map { part in
                part.map { "\\*?[]".contains($0) ? "\\\($0)" : String($0) }.joined()
            }
            return "/" + literal.joined(separator: "/") + "/"
        }
    }

    /// Where a placement lands in the slot whose main worktree is `top`.
    static func companionTarget(_ placement: CompanionPlacement, top: URL) -> URL {
        switch placement {
        case .sibling(let parts):
            return parts.reduce(top.deletingLastPathComponent()) { $0.appendingPathComponent($1, isDirectory: true) }
        case .inTree(let parts):
            return parts.reduce(top) { $0.appendingPathComponent($1, isDirectory: true) }
        }
    }

    /// After the main tree is applied and verified: each companion as a `git worktree` of its
    /// own store at its destination, brought to its snapshot the way the main tree is
    /// (`checkout --force --detach`, `clean -fd` with the companion's own excludes and never
    /// `-x`, so its ignored build output survives and its builds stay incremental; its
    /// submodules placed; its tree verified). The same recover-by-rebuild applies under an
    /// exclusive lease, and `applyTree` prunes the store's stale worktree records before an
    /// add (a gc'd slot leaves one).
    ///
    /// Companions an earlier apply placed in this slot and this one does not name are removed
    /// first: a sibling left beside the tree would be read by a build that asked for none, and
    /// an in-tree one would be recorded by the next result's `add -A`. The record of what was
    /// placed is the slot directory's `.fd-companions`, outside the worktree so that a rebuild
    /// of the main tree (which replaces its admin dir) does not forget it.
    func placeCompanions(_ plan: [PlannedCompanion], in top: URL, controller: UUID, exclusive: Bool) throws {
        let fm = FileManager.default
        let slot = top.deletingLastPathComponent()
        let record = slot.appendingPathComponent(Self.companionRecord)
        let before = ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        if before.isEmpty && plan.isEmpty { return }
        sweepStaleCompanions(before.filter { old in !plan.contains { $0.pin.dest == old } }, in: top)
        var placed: [String] = []
        // Whatever was placed is recorded even when a later companion fails, or it would
        // never be swept.
        defer {
            if placed.isEmpty {
                try? fm.removeItem(at: record)
            } else {
                try? Data(placed.map { $0 + "\n" }.joined().utf8).write(to: record)
            }
        }
        for item in plan {
            let pin = item.pin
            let target = Self.companionTarget(item.placement, top: top)
            switch item.placement {
            case .inTree(let parts):
                let relative = parts.joined(separator: "/")
                try ResultApplier.checkSafe(relative, under: top)
                // The main tree owns every path it tracks: placing over them would delete the
                // user's files from the checkout.
                if !(try git.fields(["ls-files", "-z", "--", ":(literal)\(relative)"], in: top)).isEmpty {
                    throw SyncError.includeRepo(dest: pin.dest, reason: "the worktree tracks files there")
                }
            case .sibling(let parts):
                try ResultApplier.checkSafe(parts.joined(separator: "/"), under: slot)
            }
            let store = storeURL(controller: controller, repoRoot: pin.ref.repoRoot)
            guard fm.fileExists(atPath: store.path),
                  (try? git.run(["cat-file", "-e", "\(pin.ref.commit)^{commit}"], in: store)) != nil else {
                throw SyncError.includeRepo(dest: pin.dest, reason: "its snapshot was never pushed to this host; rerun")
            }
            do {
                try withStore(store) { try applyTree(pin.ref, at: target, store: store, exclusive: exclusive, companion: true) }
            } catch SyncError.treeMismatch(let expected, let actual) {
                throw SyncError.companionTreeMismatch(dest: pin.dest, expected: expected, actual: actual)
            }
            try placeSubmodules(pin.ref, in: target, controller: controller)
            placed.append(pin.dest)
        }
    }

    /// Deletes companions a previous apply placed here. Only a directory whose `.git` file
    /// points into one of this host's stores is touched: the record is ours, but the slot is a
    /// place a run can write, and a run that replaced the directory with its own files has
    /// made them its own.
    private func sweepStaleCompanions(_ stale: [String], in top: URL) {
        let fm = FileManager.default
        let stores = root.appendingPathComponent("workspaces").resolvingSymlinksInPath().path + "/"
        for dest in stale {
            guard let placement = try? CompanionDest.place(dest, worktreeName: top.lastPathComponent) else { continue }
            let dir = Self.companionTarget(placement, top: top)
            guard let admin = Self.adminDir(dir), admin.resolvingSymlinksInPath().path.hasPrefix(stores) else { continue }
            try? fm.removeTree(at: dir)
        }
    }

    /// The companions (by `dest`) whose tracked files the run changed: those stay on the host,
    /// and the run's output says so. Checked under the companion's own excludes, and tracked
    /// files only (`--untracked-files=no`): a build writes scratch files into a sibling repo as
    /// a matter of course, and naming each run for them would teach readers to ignore the line.
    /// Best effort, like `submoduleChanges`.
    public func companionChanges(lease: CheckoutLease) async -> [String] {
        guard !lease.ref.companions.isEmpty else { return [] }
        return (try? await GitRunner.offload { [git] () -> [String] in
            lease.ref.companions.compactMap { pin in
                guard let placement = try? CompanionDest.place(pin.dest, worktreeName: lease.ref.worktreeName) else { return nil }
                let dir = Self.companionTarget(placement, top: lease.path)
                guard Self.adminDir(dir) != nil else { return nil }
                let status = (try? git.fields(Self.controllerIgnores(dir) + ["status", "--porcelain=v1", "-z", "--untracked-files=no"],
                                              in: dir)) ?? []
                return status.isEmpty ? nil : pin.dest
            }
        }) ?? []
    }
}
