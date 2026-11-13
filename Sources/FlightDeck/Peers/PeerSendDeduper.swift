import Foundation

/// Makes `flightdeck peer send` idempotent. The CLI gives up after a timeout while the app still
/// delivers, so an agent that retries an identical send used to hand the recipient the message
/// twice (a real transcript: sent 23:59:22, CLI gave up 23:59:37, delivered 23:59:39, resent and
/// delivered again 00:00:01).
///
/// An identical send (same sender, resolved target, text and idle flag) inside `window` of the
/// first one is not delivered again: while the first is in flight the repeat waits for it, and
/// after it succeeded the repeat gets its result back. A first send that failed leaves nothing
/// behind, so a retry after a failure is delivered normally. The delivery runs in its own task,
/// so a caller that disconnects mid-send does not cancel it.
@MainActor
final class PeerSendDeduper {
    struct Key: Hashable {
        let source: UUID, target: String, message: String, notifyWhenIdle: Bool
    }
    private struct Entry {
        let id: UUID
        let started: Date
        let task: Task<Any, Error>
        var sent: (at: Date, result: Any)?
    }

    /// The CLI's timeout message promises identical resends are suppressed for this long.
    static let window: TimeInterval = 120
    /// A flood of distinct sends inside one window must not grow the table without bound.
    private static let capacity = 512

    private let now: () -> Date
    private var entries: [Key: Entry] = [:]

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    func send(_ key: Key, deliver: @escaping () async throws -> Any) async throws -> Any {
        prune()
        if let entry = entries[key] {
            if let sent = entry.sent { return Self.duplicate(sent.result, secondsAgo: now().timeIntervalSince(sent.at)) }
            let result = try await entry.task.value
            return Self.duplicate(result, secondsAgo: now().timeIntervalSince(entry.started))
        }
        let id = UUID()
        let task = Task { @MainActor [weak self] () throws -> Any in
            do {
                let result = try await deliver()
                self?.finish(key, id, result: result)
                return result
            } catch {
                self?.finish(key, id, result: nil)
                throw error
            }
        }
        entries[key] = Entry(id: id, started: now(), task: task)
        return try await task.value
    }

    /// Records a success, or forgets a failure so the retry is delivered. `id` keeps a task that
    /// outlived its entry (pruned, or replaced) from touching a newer one.
    private func finish(_ key: Key, _ id: UUID, result: Any?) {
        guard entries[key]?.id == id else { return }
        if let result { entries[key]?.sent = (now(), result) } else { entries[key] = nil }
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-Self.window)
        entries = entries.filter { ($0.value.sent?.at ?? .distantFuture) > cutoff }
        guard entries.count > Self.capacity else { return }
        // Oldest first; an in-flight send is never evicted, since a repeat of it must still wait.
        let finished = entries.filter { $0.value.sent != nil }.sorted { $0.value.sent!.at < $1.value.sent!.at }
        for (key, _) in finished.prefix(entries.count - Self.capacity) { entries[key] = nil }
    }

    private static func duplicate(_ result: Any, secondsAgo: TimeInterval) -> Any {
        guard var fields = result as? [String: Any] else { return result }
        fields["duplicate"] = true
        fields["firstSentSecondsAgo"] = max(0, Int(secondsAgo))
        return fields
    }
}
