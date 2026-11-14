import Foundation

/// What claude's own transcript says was still in its prompt queue when the process that held
/// it stopped.
///
/// **Why this exists.** A prompt typed into a busy claude is not a turn yet. Claude Code queues
/// it in memory and writes only a `queue-operation` record. The prompt becomes a turn when the
/// running tool call returns. If the process exits first, the queue is gone, and a resumed
/// claude does not restore it. On 2026-11-07 two phone messages were typed into a tab that was
/// waiting on a hung `flightdeck peer ask`. That process exited 3 minutes later and Flight Deck
/// resumed the conversation, and neither message was seen again. The phone reported both
/// `neverApplied` 10 minutes later. The transcript held an `enqueue` for each and nothing after
/// it.
///
/// **The records, as Claude Code 2.1 writes them:**
/// - `enqueue` with `content`: appended to the queue.
/// - `dequeue`, no content: the head left the queue and became the next turn.
/// - `remove` with `content` (`reason` is often `absorbed_mid_turn`): that item left the queue,
///   because it was attached to the running turn or pulled back into the input box.
///
/// Whatever a replay leaves in the queue was never taken.
///
/// **The replay starts at `since` and ignores everything earlier, deliberately.** An older
/// crash can leave its own orphans in the file. They are not in any live queue, but a replay
/// that kept them would let a later `dequeue` pop one of them instead of the prompt that was
/// really taken, and that prompt would then look orphaned and be typed twice. Starting late
/// can only make the opposite mistake, where a `dequeue` of an earlier item is credited to one
/// of ours. Then that prompt is not retyped, which is how things were before this ledger
/// existed.
enum ClaudeQueueLedger {
    /// The `content` of every item still queued at the end of `transcript`, in queue order,
    /// replaying only the records stamped at or after `since`. Ends trimmed, as claude
    /// submits them. An unreadable file has nothing in it.
    static func orphanedEnqueues(in transcript: URL, since: Date) -> [String] {
        guard let data = try? Data(contentsOf: transcript),
              let text = String(data: data, encoding: .utf8)
        else { return [] }
        return orphanedEnqueues(lines: text.split(separator: "\n"), since: since)
    }

    static func orphanedEnqueues<Lines: Sequence>(lines: Lines, since: Date) -> [String]
    where Lines.Element: StringProtocol {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // `nil` holds a place for an item with no text, such as a peer message, so a later
        // `dequeue` still pops the right one.
        var queue: [String?] = []
        for line in lines {
            // Cheap reject first: almost every line is a turn, and decoding each one would
            // parse a multi-megabyte transcript for a handful of records.
            guard line.contains("\"queue-operation\""),
                  let data = String(line).data(using: .utf8),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  record["type"] as? String == "queue-operation",
                  let operation = record["operation"] as? String,
                  let at = (record["timestamp"] as? String).flatMap(stamp.date(from:)),
                  at >= since
            else { continue }
            let content = (record["content"] as? String).map(comparable)
            switch operation {
            case "enqueue":
                queue.append(content)
            case "dequeue":
                if !queue.isEmpty { queue.removeFirst() }
            case "remove":
                if let index = queue.firstIndex(where: { $0 == content }) {
                    queue.remove(at: index)
                }
            default:
                continue
            }
        }
        return queue.compactMap { $0 }
    }

    /// Whitespace at either end dropped, the same rule `PromptOutbox.reconcile` uses.
    static func comparable(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
