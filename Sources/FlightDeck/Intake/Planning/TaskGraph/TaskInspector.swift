import IntakeKit
import SwiftUI

/// The inspector's Task mode: the selected task in full — header, description, acceptance, what
/// an edit sets, delivery, reopen reason, the five link groups (each a button that selects that
/// task) and, when Task Changes is showing, what the round changed in it, word by word.
struct TaskInspector: View {
    let set: TaskSet
    let id: String?
    let diff: TaskSetDiff.Entry?
    /// The set `diff` was taken against: where the title of a link the diff removed is found,
    /// since the task is no longer in `set`.
    var previous: TaskSet?
    var onSelect: (String) -> Void

    static let placeholder = "Select a task to see it here."

    init(set: TaskSet, id: String?, diff: TaskSetDiff.Entry? = nil, previous: TaskSet? = nil,
         onSelect: @escaping (String) -> Void) {
        self.set = set; self.id = id; self.diff = diff; self.previous = previous; self.onSelect = onSelect
    }

    var body: some View {
        if let node = id.flatMap({ set.node($0) }) {
            VStack(alignment: .leading, spacing: 10) {
                header(node)
                if let description = node.description, !description.isEmpty {
                    Text(description).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let acceptance = node.acceptance, !acceptance.isEmpty {
                    section("Acceptance") { Text(acceptance).font(.callout).fixedSize(horizontal: false, vertical: true) }
                }
                if let edits = node.edits, !Self.editLines(edits).isEmpty {
                    section("Changes to this task") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Self.editLines(edits), id: \.0) { fieldLine($0.0, $0.1) }
                        }
                    }
                }
                if let delivery = node.delivery { fieldLine("Delivery", Self.delivery(delivery)) }
                if let reason = node.reason { fieldLine("Reopened because", reason) }
                links(node)
                if let diff { changes(diff) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("task-inspector")
        } else {
            Text(Self.placeholder)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("task-inspector-empty")
        }
    }

    // MARK: - Header

    private func header(_ node: TaskSet.Node) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            FlowBadges(badges: Self.badges(node))
            Text(node.title).font(.headline).strikethrough(node.isDropped || node.tone == .removed)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Text(node.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                ForEach(Self.facts(node), id: \.self) { fact in
                    Text("·").font(.caption).foregroundStyle(.tertiary)
                    Text(fact).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let drift = Self.driftLine(node.drift) {
                Text(drift).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if !node.reviewEdited.isEmpty {
                Text(Self.reviewEditedLine(node.reviewEdited))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Links

    @ViewBuilder private func links(_ node: TaskSet.Node) -> some View {
        let groups = [("Depends on", set.dependsOn(node.id)), ("Needed by", set.neededBy(node.id)),
                      ("Child of", set.parents(node.id)), ("Parent of", set.children(node.id)),
                      ("Related to", set.related(node.id))].filter { !$0.1.isEmpty }
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(groups, id: \.0) { relation, items in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(relation).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 84, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(items) { linkButton($0.id, title: $0.title) }
                        }
                    }
                }
            }
        }
    }

    private func linkButton(_ target: String, title: String, tint: Color? = nil, struck: Bool = false) -> some View {
        Button { onSelect(target) } label: {
            (Text(title).font(.callout) + Text("  " + target).font(.caption.monospaced()).foregroundColor(.secondary))
                .strikethrough(struck)
                .foregroundStyle(tint ?? .primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .disabled(!Self.isLinkEnabled(target, in: set))
        .help(Self.isLinkEnabled(target, in: set) ? "Select this task" : "No longer in the plan")
        .accessibilityIdentifier("task-link-\(target)")
    }

    // MARK: - Changes

    @ViewBuilder private func changes(_ entry: TaskSetDiff.Entry) -> some View {
        if !entry.fields.isEmpty || !entry.links.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                Text("CHANGED IN THIS ROUND").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(entry.fields, id: \.field) { change in
                    section(change.field.uppercased()) {
                        Text(Self.marked(old: change.old, new: change.new)).font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                ForEach(entry.links, id: \.relation) { change in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(change.relation).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 84, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(change.added, id: \.self) { target in
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("+").font(.callout.monospaced()).foregroundStyle(TaskChangeTone.added)
                                    linkButton(target, title: title(of: target), tint: TaskChangeTone.added)
                                }
                            }
                            ForEach(change.removed, id: \.self) { target in
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("−").font(.callout.monospaced()).foregroundStyle(TaskChangeTone.removed)
                                    linkButton(target, title: title(of: target), tint: TaskChangeTone.removed, struck: true)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// A linked task's title: from the plan, else from the one the diff was taken against (a
    /// removed link's task is only there), else its id.
    private func title(of target: String) -> String { Self.title(of: target, in: set, previous: previous) }

    static func title(of target: String, in set: TaskSet, previous: TaskSet?) -> String {
        set.node(target)?.title ?? previous?.node(target)?.title ?? target
    }

    /// A link selects its task only while the task is in the plan; a removed link's target isn't.
    static func isLinkEnabled(_ target: String, in set: TaskSet) -> Bool { set.node(target) != nil }

    /// "Edited in review: Title, Description" — display names, in `Field.allCases` order.
    static func reviewEditedLine(_ fields: Set<TaskSet.Field>) -> String {
        let names = TaskSet.Field.allCases.filter(fields.contains).map { $0.rawValue.capitalized }
        return "Edited in review: " + names.joined(separator: ", ")
    }

    // MARK: - Pieces

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func fieldLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Words

    /// Origin first, then what the task is marked with: the round's change, a Revise round, a
    /// review drop, drift, and its status.
    static func badges(_ node: TaskSet.Node) -> [(text: String, color: Color)] {
        var out: [(text: String, color: Color)] = [(origin(node.origin), .secondary)]
        switch node.tone {
        case .none: break
        case .added: out.append(("Added", TaskChangeTone.added))
        case .removed: out.append(("Removed", TaskChangeTone.removed))
        case .changed: out.append(("Changed", TaskChangeTone.changed))
        case .revised: out.append(("Revised", .purple))
        }
        if node.isDropped { out.append(("Dropped in review", .red)) }
        switch node.drift {
        case nil, .holds?: break
        case .drifted?: out.append(("Drifted", .orange))
        case .impossible?: out.append(("Can't apply", .red))
        }
        out.append((statusWord(node.status), .secondary))
        return out
    }

    static func origin(_ origin: TaskSet.Origin) -> String {
        switch origin {
        case .new: "New"
        case .followUp(let of): "Follow-up on \(of)"
        case .edit: "Edit"
        case .reopen: "Reopen"
        case .existing: "Existing"
        }
    }

    static func statusWord(_ status: TaskSet.Status) -> String {
        switch status {
        case .ready: "Ready"
        case .blocked: "Blocked"
        case .inProgress: "In progress"
        case .done: "Done"
        case .deferred: "Deferred"
        case .notReleased: "Not released"
        }
    }

    /// "P1 · task · storage · labels: ui, prefs" — the short fields, after the id.
    static func facts(_ node: TaskSet.Node) -> [String] {
        var out: [String] = []
        if let priority = node.priority { out.append("P\(priority)") }
        if let type = node.type { out.append(type) }
        if let kind = node.taskKind { out.append(kind) }
        if !node.labels.isEmpty { out.append("labels: " + node.labels.joined(separator: ", ")) }
        if let holder = node.holder { out.append("held by \(holder)") }
        return out
    }

    static func driftLine(_ drift: OpDrift?) -> String? {
        switch drift {
        case nil, .holds?: nil
        case .drifted(let reason, _)?: "Drifted since the plan was made: \(reason)"
        case .impossible(let reason)?: "Can't be applied: \(reason)"
        }
    }

    static func editLines(_ set: FieldSet) -> [(String, String)] {
        var out: [(String, String)] = []
        if let title = set.title { out.append(("Title", title)) }
        if let priority = set.priority { out.append(("Priority", "P\(priority)")) }
        if let description = set.description { out.append(("Description", description)) }
        if let acceptance = set.acceptance { out.append(("Acceptance", acceptance)) }
        return out
    }

    static func delivery(_ d: Delivery) -> String {
        let rating = switch d.rating {
        case .clarifying: "Clarifying"
        case .scopeChange: "Scope change"
        case .invalidating: "Invalidating"
        }
        return "\(rating): \(d.reason)"
    }

    /// Old and new in one run of text: kept words plain, dropped ones struck through in red,
    /// added ones on green — the plan diff's marks, for a field.
    static func marked(old: String?, new: String?) -> AttributedString {
        var out = AttributedString()
        let runs = WordDiff.runs(old ?? "", new ?? "")
        for (i, run) in runs.enumerated() {
            // "P2 P1", not "P2P1": a replaced last word has no space of its own before its successor.
            let spaced = run.kind == .removed && i + 1 < runs.count && runs[i + 1].kind == .added
                && !(run.text.last?.isWhitespace ?? true)
            var piece = AttributedString(spaced ? run.text + " " : run.text)
            switch run.kind {
            case .same: break
            case .removed:
                piece.strikethroughStyle = .single
                piece.foregroundColor = TaskChangeTone.removed
                piece.backgroundColor = TaskChangeTone.removed.opacity(0.12)
            case .added:
                piece.foregroundColor = Color.primary
                piece.backgroundColor = TaskChangeTone.added.opacity(0.22)
            }
            out += piece
        }
        return out
    }
}

/// Badges that wrap onto a second line in a narrow column.
private struct FlowBadges: View {
    let badges: [(text: String, color: Color)]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(Array(badges.enumerated()), id: \.offset) { _, badge in
                TaskBadge(text: badge.text, color: badge.color)
            }
        }
    }
}

/// Left to right, wrapping to the next line when the row is full.
private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, arrange(width: bounds.width, subviews).origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), origins)
    }
}
