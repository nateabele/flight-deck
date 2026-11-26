import FleetKit
import Foundation
import IntakeKit

/// What a seat row's footer and activity panel say, derived from `SeatRowModel` and nothing else
/// — pure, so the collapsed summary, the file tree and the rhythm strip are tested without a
/// view. `SeatRow` and `SeatActivityPanel` only draw what is here.

/// The footer's one line of words beside the segments: the agent's checklist, or — when it kept
/// none — how much it has done instead.
enum SeatFooterSummary: Equatable {
    /// `number` is the item in progress (1-based), `total` the list's length.
    case checklist(done: Int, number: Int, total: Int, current: String?)
    case counts(files: Int, actions: Int)

    var text: String {
        switch self {
        case let .checklist(_, number, total, current):
            return current.map { "\(number) of \(total) · \($0)" } ?? "\(number) of \(total)"
        case let .counts(files, actions):
            let parts = [files > 0 ? "\(files) file\(files == 1 ? "" : "s")" : nil,
                         actions > 0 ? "\(actions) action\(actions == 1 ? "" : "s")" : nil]
            return parts.compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// One row of the panel's file tree, already flattened in display order.
struct SeatFileRow: Equatable, Identifiable {
    enum Kind: Equatable {
        case folder(count: Int)
        case file(kinds: [ActivityKind], newest: Bool)
    }
    let id: String
    let name: String
    let depth: Int
    let kind: Kind
    /// A file's `ActivityFile.path`, which is how the row is matched to `SeatRowModel.flash`.
    var path: String?
}

struct SeatFileTree: Equatable {
    var rows: [SeatFileRow]
    /// Files left out by the row cap — the "+N more".
    var hidden: Int
}

/// One tick of the rhythm strip.
struct SeatRhythmTick: Equatable, Identifiable {
    let id: Int
    let kind: ActivityKind
    /// The hover text: the action, its object and when it began.
    let help: String
    /// 0...1 of the strip's height: how long the action ran before the next began.
    let height: Double
    /// A quiet stretch preceded this tick — the early sign of a stall.
    let gapBefore: Bool
}

extension SeatRowModel {
    /// Rows the panel's file tree may spend before it says "+N more".
    static let fileTreeRows = 12

    /// Nil when there is nothing to say yet, which hides the footer's summary.
    var footerSummary: SeatFooterSummary? {
        if let checklist, checklist.total > 0 {
            let done = min(checklist.done, checklist.total)
            return .checklist(done: done, number: min(done + 1, checklist.total), total: checklist.total,
                              current: checklist.current)
        }
        let files = fileCount, actions = recent.count
        return files + actions > 0 ? .counts(files: files, actions: actions) : nil
    }

    /// Distinct files touched — the recorded list when there is one, else the per-directory
    /// counts an older `activity.json` carries.
    var fileCount: Int {
        files.isEmpty ? footprintAll.reduce(0) { $0 + $1.count } : files.count
    }

    /// Whether the triangle has anything to open: the panel always carries the context, so a
    /// seat with any signal at all has one.
    var hasDetail: Bool { footerSummary != nil || inputTokens != nil }

    /// "38%", for the footer's gauge; nil for a model whose window is not known.
    var contextPercent: Int? { contextFraction.map { Int((min(max($0, 0), 1) * 100).rounded()) } }

    /// The panel's context line: "38% · 76k of 200k tokens", or just the tokens when the
    /// model's window is not known.
    var contextLine: String? {
        guard let tokens = inputTokens else { return nil }
        guard let percent = contextPercent, let window = contextWindow else { return "\(SeatRow.tokens(tokens)) tokens" }
        return "\(percent)% · \(SeatRow.tokens(tokens)) of \(SeatRow.tokens(window)) tokens"
    }

    // MARK: - File tree

    /// Folders first, then files, each alphabetical; a folder shows how many files lie under
    /// it. At most `cap` rows are spent depth-first and what is left is counted in `hidden`.
    /// The most recently touched file (the last) is the `newest`. A file outside the project
    /// (an absolute path) sits under its parent directory's name, as the footprint counts it.
    static func fileTree(_ files: [ActivityFile], cap: Int = fileTreeRows) -> SeatFileTree {
        final class Node {
            var children: [String: Node] = [:]
            var file: ActivityFile?
            var files: Int { file != nil ? 1 : children.values.reduce(0) { $0 + $1.files } }
        }
        let root = Node()
        for file in files {
            var parts = file.path.split(separator: "/").map(String.init)
            if file.path.hasPrefix("/") { parts = [footprintBucket(file.path), parts.last ?? file.path] }
            var node = root
            for part in parts.dropLast() {
                if let next = node.children[part] { node = next; continue }
                let next = Node()
                node.children[part] = next
                node = next
            }
            let leaf = Node()
            leaf.file = file
            node.children[parts.last ?? file.path] = leaf
        }
        let newest = files.last?.path
        var rows: [SeatFileRow] = [], hidden = 0
        func walk(_ node: Node, depth: Int, prefix: String) {
            let ordered = node.children.sorted { a, b in
                let aFile = a.value.file != nil, bFile = b.value.file != nil
                return aFile != bFile ? !aFile : a.key.localizedStandardCompare(b.key) == .orderedAscending
            }
            for (name, child) in ordered {
                guard rows.count < cap else { hidden += child.files; continue }
                let id = prefix + "/" + name
                if let file = child.file {
                    rows.append(SeatFileRow(id: id, name: name, depth: depth,
                                            kind: .file(kinds: file.kinds, newest: file.path == newest), path: file.path))
                } else {
                    rows.append(SeatFileRow(id: id, name: name + "/", depth: depth, kind: .folder(count: child.files)))
                    walk(child, depth: depth + 1, prefix: id)
                }
            }
        }
        walk(root, depth: 0, prefix: "")
        return SeatFileTree(rows: rows, hidden: hidden)
    }

    // MARK: - Rhythm

    /// One tick per recent action, newest last. Height follows how long the action ran, with a
    /// floor so a quick one is still visible; a quiet stretch (as long as the row's own "quiet"
    /// threshold) leaves a gap after it.
    static func rhythm(_ recent: [ActivityEvent]) -> [SeatRhythmTick] {
        var ticks: [SeatRhythmTick] = []
        for (i, event) in recent.enumerated() {
            let gap = i > 0 && (recent[i - 1].duration ?? 0) >= AgentActivityRules.quiet
            let height = event.duration.map { min(1, 0.25 + max(0, $0) / 20) } ?? 0.25
            let time = event.at.formatted(date: .omitted, time: .standard)
            ticks.append(SeatRhythmTick(id: i, kind: event.kind,
                                        help: ([verb(event.kind), event.object].compactMap { $0 }).joined(separator: " ") + " · " + time,
                                        height: height, gapBefore: gap))
        }
        return ticks
    }

    static func verb(_ kind: ActivityKind) -> String {
        switch kind {
        case .think: "Thinking"
        case .read: "Reading"
        case .search: "Searching"
        case .run: "Running"
        case .edit: "Editing"
        case .other: "Using"
        }
    }
}
