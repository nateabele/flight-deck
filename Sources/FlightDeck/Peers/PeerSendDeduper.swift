import Foundation

/// Makes `flightdeck peer send` idempotent. The CLI gives up after a timeout while the app still
/// delivers, so an agent that retries an identical send used to hand the recipient the message
/// twice (a real transcript: sent 23:59:22, CLI gave up 23:59:37, delivered 23:59:39, resent and
/// delivered again 00:00:01).
///
/// An identical send (same sender, resolved target, text and idle flag) inside `window` of the
/// first one is not delivered again: while the first is in flight the repeat waits for it, and
/// after it succeeded the repeat gets its result back. A first send that failed leaves nothing
/// behind, so a retry after a failure is delivered normally. A first send whose outcome is unknown
/// is sent again under the same ids: a helper takes an id once, so the message arrives once whether
/// or not the first did, and the repeat is never called a duplicate of one that was lost.
/// It stays unknown until one is confirmed or the window ends: a repeat that fails says nothing
/// about the first. The ids of an unknown send are kept in `PeerSendJournal`, so the same command
/// after a restart of the app still goes out under them; where that cannot be written, the failure
/// says that it does not take ids once.
/// The delivery runs in its own task, so a caller that disconnects mid-send does not cancel it.
@MainActor
final class PeerSendDeduper {
    struct Key: Hashable {
        let source: UUID, target: String, message: String, notifyWhenIdle: Bool
    }
    /// The ids the message and its idle subscription go out under.
    struct IDs: Equatable {
        let message: String, subscription: String
        init(message: String = UUID().uuidString.lowercased(), subscription: String = UUID().uuidString.lowercased()) {
            self.message = message; self.subscription = subscription
        }
    }
    private enum Outcome { case sent(Any), unknown(takesIDsOnce: Bool) }
    private struct Entry {
        let id: UUID, ids: IDs
        let started: Date
        let task: Task<Any, Error>
        var ended: (at: Date, outcome: Outcome)?
    }

    /// The CLI's "outcome unknown" text promises that an identical resend arrives once for this long.
    static let window: TimeInterval = 120
    /// A flood of distinct sends inside one window must not grow the table without bound.
    private static let capacity = 512

    private let now: () -> Date
    private let journal: PeerSendJournal?
    private let log: (String) -> Void
    private var entries: [Key: Entry] = [:]
    /// Unknown sends of an app that ended, until the same send comes again. Also what is on disk.
    private var restored: [String: PeerSendJournal.Record] = [:]
    private var onDisk: Set<String> = []
    /// False while the journal could not be read, which is tried again at the next send.
    private var loaded = true
    /// One line each time the journal goes from usable to not.
    private var unusable = false

    init(now: @escaping () -> Date = Date.init, journal: PeerSendJournal? = nil, log: @escaping (String) -> Void = { _ in }) {
        self.now = now; self.journal = journal; self.log = log
        loadJournal()
    }

    private func loadJournal() {
        guard let journal else { return }
        guard let records = journal.load(since: now().addingTimeInterval(-Self.window)) else { loaded = false; usable(false); return }
        loaded = true; usable(true)
        // What this process has handled since is newer than what was on disk.
        restored.merge(records) { mine, _ in mine }
        onDisk.formUnion(records.keys)
    }
    private func usable(_ yes: Bool) {
        if !yes, !unusable {
            log("peer send journal not used: another process holds its lock, or it cannot be written. "
                + "A send of unknown outcome that is repeated can be delivered twice.")
        }
        unusable = !yes
    }

    func send(_ key: Key, deliver: @escaping (IDs) async throws -> Any) async throws -> Any {
        prune()
        if !loaded { loadJournal() }
        var ids = IDs(), unsettled: Bool?
        if let entry = entries[key] {
            switch entry.ended?.outcome {
            case .sent(let result):
                return Self.duplicate(result, secondsAgo: now().timeIntervalSince(entry.ended?.at ?? now()))
            case nil:
                let result = try await entry.task.value
                return Self.duplicate(result, secondsAgo: now().timeIntervalSince(entry.started))
            case .unknown(let once): ids = entry.ids; unsettled = once
            }
        } else if let record = restored[PeerSendJournal.digest(key)], record.at > now().addingTimeInterval(-Self.window) {
            ids = IDs(message: record.message, subscription: record.subscription); unsettled = record.once
        }
        restored[PeerSendJournal.digest(key)] = nil
        let id = UUID()
        let task = Task { @MainActor [weak self, ids, unsettled] () throws -> Any in
            do {
                let result = try await deliver(ids)
                self?.finish(key, id, .sent(result), ids)
                return result
            } catch {
                // The first copy arrived and a person turned it down: that settles it.
                if case PeerFailure.denied = error { self?.finish(key, id, nil, ids); throw error }
                if case PeerFailure.unknown(let why, let once) = error {
                    throw PeerFailure.unknown(why, takesIDsOnce: self?.finish(key, id, .unknown(takesIDsOnce: once), ids) ?? once)
                }
                guard let unsettled else { self?.finish(key, id, nil, ids); throw error }
                throw PeerFailure.unknown("an earlier copy may still arrive; this time: \(error)",
                                          takesIDsOnce: self?.finish(key, id, .unknown(takesIDsOnce: unsettled), ids) ?? unsettled)
            }
        }
        entries[key] = Entry(id: id, ids: ids, started: now(), task: task)
        return try await task.value
    }

    /// Records how a send ended, or forgets a failure so the retry is delivered. `id` keeps a task
    /// that outlived its entry (pruned, or replaced) from touching a newer one. Returns whether an
    /// unknown send takes ids once: not if the journal could not keep them.
    @discardableResult
    private func finish(_ key: Key, _ id: UUID, _ outcome: Outcome?, _ ids: IDs) -> Bool {
        guard entries[key]?.id == id else { return true }
        var outcome = outcome
        if let journal {
            let digest = PeerSendJournal.digest(key)
            if case .unknown(let once) = outcome {
                let kept = journal.update(digest, to: .init(key: digest, message: ids.message, subscription: ids.subscription,
                                                            at: now(), once: once), since: now().addingTimeInterval(-Self.window))
                usable(kept)
                if kept { onDisk.insert(digest) } else { outcome = .unknown(takesIDsOnce: false) }
            } else if onDisk.remove(digest) != nil {
                usable(journal.update(digest, to: nil, since: now().addingTimeInterval(-Self.window)))
            }
        }
        if let outcome { entries[key]?.ended = (now(), outcome) } else { entries[key] = nil }
        if case .unknown(let once)? = outcome { return once }
        return true
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-Self.window)
        entries = entries.filter { ($0.value.ended?.at ?? .distantFuture) > cutoff }
        guard entries.count > Self.capacity else { return }
        // Oldest first; an in-flight send is never evicted, since a repeat of it must still wait.
        let finished = entries.filter { $0.value.ended != nil }.sorted { $0.value.ended!.at < $1.value.ended!.at }
        for (key, _) in finished.prefix(entries.count - Self.capacity) { entries[key] = nil }
    }

    private static func duplicate(_ result: Any, secondsAgo: TimeInterval) -> Any {
        guard var fields = result as? [String: Any] else { return result }
        fields["duplicate"] = true
        fields["firstSentSecondsAgo"] = max(0, Int(secondsAgo))
        return fields
    }
}
