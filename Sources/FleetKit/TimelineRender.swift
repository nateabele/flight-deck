import Foundation

/// One row's worth of conversation: an item, plus the result that answers it when the item is a
/// call and the window holds one.
///
/// In `FleetKit` rather than in the phone's view for the reason `TimelineFeed`'s doc comment
/// gives: the fold's one hard invariant — pairing a `toolResult` with its `toolCall` across a
/// page boundary and never dropping a result whose call is on an adjacent page — is exactly the
/// kind of thing the macOS unit suite must be able to hold, not something behind a booted
/// simulator. The ghost-append that needs `PromptOutboxEntry` stays in the model layer as a thin
/// wrapper over this pure fold; this type and `TimelineRender.entries(from:)` know nothing about
/// the outbox.
public struct TimelineEntry: Identifiable, Hashable, Sendable {
    public let item: TimelineItem
    public let result: TimelineItem?
    public var id: String { item.id }

    /// A synthetic entry for a `.delivered` outbox message, never a record the agent wrote.
    /// Detected by id prefix rather than a stored field: the id is the one thing the ghost
    /// wrapper controls, and a second flag would be a second place the two could disagree. The
    /// wrapper lives in `SessionTimelineModel`; the pure fold here never produces one.
    public var isGhost: Bool { item.id.hasPrefix("ghost:") }

    public init(item: TimelineItem, result: TimelineItem?) {
        self.item = item
        self.result = result
    }
}

public enum TimelineRender {
    /// Folds every tool result into the call it answers, so a command and its output are one row
    /// rather than two that read as two unrelated events.
    ///
    /// **Paired on `callID` — the agent's own id — and never on position.** A session running two
    /// tools at once interleaves their records, so "the next result" is a different call's output
    /// about half the time.
    ///
    /// **A result is only folded away when its call is actually here.** A page boundary can land
    /// between the two, and dropping a result whose call is on the previous page would delete
    /// content from the screen. So the set of calls present is what decides, not merely the
    /// result having an id.
    ///
    /// **Only the first result for a call folds.** A second result for the same call is not the
    /// pair the call is missing — it is duplicate content — so it stays its own row rather than
    /// vanishing silently.
    ///
    /// **A slash command takes the output that follows it**, `local-command-stdout`, the same
    /// way: `/rename Phone` and "Session renamed to: Phone" are one row. This one IS paired on
    /// position, because there is no id to pair on and nothing interleaves: claude writes the
    /// command and its output back to back, before the agent says anything.
    public static func entries(from items: [TimelineItem]) -> [TimelineEntry] {
        commandFolded(callFolded(items))
    }

    /// The `command-name` notice a slash command becomes (see `ClaudeTimelineMapper.foldCommands`).
    public static let commandTool = "command-name"
    /// The output a local slash command prints.
    public static let commandOutputTool = "local-command-stdout"

    public static func isCommand(_ item: TimelineItem) -> Bool {
        item.kind == .systemNotice && item.body.tool == commandTool
    }

    public static func isCommandOutput(_ item: TimelineItem) -> Bool {
        item.kind == .systemNotice && item.body.tool == commandOutputTool
    }

    private static func commandFolded(_ entries: [TimelineEntry]) -> [TimelineEntry] {
        guard entries.contains(where: { isCommand($0.item) }) else { return entries }
        var out: [TimelineEntry] = []
        out.reserveCapacity(entries.count)
        var index = entries.startIndex
        while index < entries.endIndex {
            let entry = entries[index]
            let next = entries.index(after: index)
            // Not across a spilled body: a placeholder row draws a skeleton, never a fold.
            if isCommand(entry.item), entry.result == nil, !entry.item.body.isPlaceholder,
               next < entries.endIndex, isCommandOutput(entries[next].item),
               !entries[next].item.body.isPlaceholder, foldsWhole(entries[next].item.body.text) {
                out.append(TimelineEntry(item: entry.item, result: entries[next].item))
                index = entries.index(after: next)
            } else {
                out.append(entry)
                index = next
            }
        }
        return out
    }

    /// The most output a command row carries. Longer output (a `/context` table) keeps a row
    /// of its own, which clamps and opens a screen with the rest, so the command row never
    /// has to.
    public static let commandOutputMaxLines = 12
    public static let commandOutputMaxCharacters = 1_200

    static func foldsWhole(_ text: String) -> Bool {
        text.count <= commandOutputMaxCharacters
            && text.reduce(into: 1) { if $1 == "\n" { $0 += 1 } } <= commandOutputMaxLines
    }

    private static func callFolded(_ items: [TimelineItem]) -> [TimelineEntry] {
        var resultsByCall: [String: TimelineItem] = [:]
        var callsPresent: Set<String> = []
        for item in items {
            guard let callID = item.body.callID else { continue }
            switch item.kind {
            case .toolResult: if resultsByCall[callID] == nil { resultsByCall[callID] = item }
            case .toolCall: callsPresent.insert(callID)
            default: break
            }
        }
        return items.compactMap { item -> TimelineEntry? in
            guard let callID = item.body.callID else { return TimelineEntry(item: item, result: nil) }
            switch item.kind {
            case .toolCall:
                return TimelineEntry(item: item, result: resultsByCall[callID])
            case .toolResult:
                let isWinner = resultsByCall[callID]?.id == item.id
                return (isWinner && callsPresent.contains(callID))
                    ? nil : TimelineEntry(item: item, result: nil)
            default:
                return TimelineEntry(item: item, result: nil)
            }
        }
    }
}
