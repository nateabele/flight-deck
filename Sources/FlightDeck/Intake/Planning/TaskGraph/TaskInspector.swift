import FleetKit
import IntakeKit
import SwiftUI

/// The inspector's Task mode: the selected task in full — header, description, acceptance, what
/// an edit sets, delivery, reopen reason, the five link groups (each a button that selects that
/// task) and, when Task Changes is showing, what the round changed in it, word by word.
///
/// In review (`editing`, spec §7.2–§7.4, §7.6) the task's fields are editable, each link group
/// has "+" and "−", and the task can be dropped (with its cascade listed first) or restored; a
/// drifted op shows Confirm and Drop, an in-progress edit its holder and rating. Every other
/// state passes no `editing` and reads as before.
struct TaskInspector: View {
    let set: TaskSet
    let id: String?
    let diff: TaskSetDiff.Entry?
    /// The set `diff` was taken against: where the title of a link the diff removed is found,
    /// since the task is no longer in `set`.
    var previous: TaskSet?
    /// Review only.
    var editing: TaskEditActions?
    /// A field (by editor id) took the keyboard, with how to commit its draft now, or gave it up
    /// (nil): ⌘↩ is the field's while it has it, and Release commits it first.
    var onFieldFocus: (_ editor: String, _ commit: (() -> Bool)?) -> Void
    var onSelect: (String) -> Void
    /// Review only, and not for a single task: send this task (by id) back with a note to start from.
    var onSendBack: ((_ id: String, _ note: String) -> Void)?
    /// The body of the plan's `fd-arch` blocks (`ArchInspectorSection.body(of:)`); nil when the plan
    /// has none, and the "Architecture" section does not show.
    var archBody: String?
    /// Released only: a task whose swarm agent waits on a person gets a Blocked section first.
    var blocked: BlockedTaskContext?
    /// What the plan's ETA says of the task (spec §9.1); nil with no estimates to show.
    var eta: TaskETA?

    /// The link group whose "+" picker is open.
    @State private var picking: LinkGroup?
    /// Why the last add to a group was refused, by group.
    @State private var linkErrors: [LinkGroup: String] = [:]
    @State private var confirmingDrop = false

    static let placeholder = "Select a task to see it here."

    init(set: TaskSet, id: String?, diff: TaskSetDiff.Entry? = nil, previous: TaskSet? = nil,
         editing: TaskEditActions? = nil, onFieldFocus: @escaping (_ editor: String, _ commit: (() -> Bool)?) -> Void = { _, _ in },
         onSelect: @escaping (String) -> Void, onSendBack: ((_ id: String, _ note: String) -> Void)? = nil,
         archBody: String? = nil, blocked: BlockedTaskContext? = nil, eta: TaskETA? = nil) {
        self.set = set; self.id = id; self.diff = diff; self.previous = previous
        self.editing = editing; self.onFieldFocus = onFieldFocus; self.onSelect = onSelect; self.onSendBack = onSendBack
        self.archBody = archBody
        self.blocked = blocked
        self.eta = eta
    }

    var body: some View {
        if let node = id.flatMap({ set.node($0) }) {
            let fields = editing == nil || node.isDropped || node.opIndex == nil ? [] : Self.editableFields(node)
            VStack(alignment: .leading, spacing: 10) {
                header(node)
                if let eta {
                    let lines = Self.estimateLines(node, eta: eta, estimateIsEditable: !fields.isEmpty)
                    let history = Self.historyRows(node, eta: eta)
                    if !lines.isEmpty || !history.isEmpty {
                        section("Estimate") {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(lines, id: \.label) { fieldLine($0.label, $0.value) }
                                ForEach(Array(history.enumerated()), id: \.offset) { _, row in
                                    Text(row).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
                if let blocked, let blocker = blocked.blocker(node) {
                    // A new block (or another task's) is a fresh form, not the last one's drafts.
                    BlockedSection(blocker: blocker, send: blocked.send, open: blocked.open)
                        .id("\(blocker.session)|\(blocker.summary)|\(blocker.form?.fields.map(\.id) ?? [])")
                }
                if let editing, let dropped = Self.droppedChange(node, ops: editing.service.reviewOps(editing.intakeID)) {
                    droppedChange(dropped, editing)
                }
                if let editing, let op = node.opIndex { review(node, op: op, editing) }
                if !fields.isEmpty, let editing, let op = node.opIndex {
                    fieldEditors(node, op: op, fields: fields, editing)
                } else {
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
                }
                if let archBody {
                    // Keyed on the text too: an edited block is a new viewer, not a stale one.
                    ArchInspectorSection(body: archBody, refs: node.archRefs, taskID: node.id,
                                         chips: ArchTaskChips.chips(set), onSelect: onSelect)
                        .id("\(node.id)|\(archBody.hashValue)")
                }
                if let delivery = node.delivery { fieldLine("Delivery", Self.delivery(delivery)) }
                if let reason = node.reason { fieldLine("Reopened because", reason) }
                links(node)
                if let diff { changes(diff) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: id) { _, _ in
                picking = nil
                linkErrors = [:]
                confirmingDrop = false
            }
            .accessibilityIdentifier("task-inspector")
        } else {
            // No task selected: the set at a glance.
            TaskSetSummaryView(set: set, onSelect: onSelect)
        }
    }

    // MARK: - Header

    private func header(_ node: TaskSet.Node) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            FlowBadges(badges: Self.badges(node, in: set, previous: previous))
            Text(node.title).font(.headline).strikethrough(node.isDropped || node.tone == .removed)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                let shown = TaskItemStyle.shownID(node)
                if let shown { Text(shown).font(.caption.monospaced()).foregroundStyle(.secondary) }
                ForEach(Array(Self.facts(node).enumerated()), id: \.element) { i, fact in
                    if shown != nil || i > 0 { Text("·").font(.caption).foregroundStyle(.tertiary) }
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

    // MARK: - Review

    /// An edit or reopen the review dropped on a task kept ops or edges still draw (`droppedOp`):
    /// the task stays, so the drop is said here, with its Restore.
    private func droppedChange(_ dropped: (line: String, op: Int), _ editing: TaskEditActions) -> some View {
        HStack(spacing: 8) {
            Text(dropped.line).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Restore") { editing.restore(dropped.op) }
                .help("Put this change back in the plan")
                .accessibilityIdentifier("task-restore-change")
        }
        .controlSize(.small)
    }

    /// "Edit dropped in review" or "Reopen dropped in review", and the op Restore puts back; nil
    /// when the task has no dropped change of its own. `ops` by stable index (`reviewOps`).
    static func droppedChange(_ node: TaskSet.Node, ops: [ChangeOp]) -> (line: String, op: Int)? {
        guard let op = node.droppedOp else { return nil }
        let word = if case .reopen? = ops[safe: op] { "Reopen" } else { "Edit" }
        return ("\(word) dropped in review", op)
    }

    /// Drop or Restore, then what the review must decide about this task: its drift, and the
    /// rating an in-progress holder is told with (spec §7.6).
    @ViewBuilder private func review(_ node: TaskSet.Node, op: Int, _ editing: TaskEditActions) -> some View {
        if node.isDropped {
            HStack(spacing: 8) {
                Text("Dropped in review").font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Restore") { editing.restore(op) }
                    .help("Put this task back in the plan, with everything its drop took")
                    .accessibilityIdentifier("task-restore")
            }
            .controlSize(.small)
        } else {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                // A drifted task's Send Back… is its drift's, which starts the note with the change.
                if let onSendBack, editing.drifts(for: node, in: set).isEmpty {
                    Button("Send Back…") { onSendBack(node.id, "") }
                        .help("Send this task back to planning with a note")
                        .accessibilityIdentifier("task-send-back")
                }
                Button(Self.dropWords(node.origin).button, role: .destructive) { confirmingDrop = true }
                    .help(Self.dropWords(node.origin).help)
                    .accessibilityIdentifier("task-drop")
                    .popover(isPresented: $confirmingDrop, arrowEdge: .bottom) {
                        TaskDropConfirmation(editing: editing, node: node) { confirmingDrop = false }
                    }
            }
            .controlSize(.small)
            ForEach(editing.drifts(for: node, in: set), id: \.op) { drift in
                section("Changed since triage") {
                    VStack(alignment: .leading, spacing: 4) {
                        // The task's own drift is in the header already; an edge's is said here.
                        if drift.op != op {
                            Text(drift.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                            Text(drift.reason).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        if drift.op == op, let line = Self.driftStatusLine(planned: node.status, live: editing.liveState(op)) {
                            Text(line).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("task-drift-status")
                        }
                        if let suggested = drift.suggested { fieldLine("Suggested rating", Self.ratingWord(suggested)) }
                        HStack(spacing: 8) {
                            if editing.isConfirmed(drift.op) {
                                Text("Confirmed").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button("Confirm") { editing.confirmDrift(drift.op) }
                                    .help("Release this as planned, against the task as it is now")
                                    .accessibilityIdentifier("task-confirm-\(drift.op)")
                            }
                            Button("Drop", role: .destructive) {
                                if drift.op == op { confirmingDrop = true } else { editing.removeEdge(drift.op) }
                            }
                            .accessibilityIdentifier("task-drift-drop-\(drift.op)")
                            if let onSendBack {
                                Button("Send Back…") { onSendBack(node.id, Self.sendBackNote(reason: drift.reason, suggested: drift.suggested)) }
                                    .help("Send this task back to planning, with the change as the note")
                                    .accessibilityIdentifier("task-drift-send-back-\(drift.op)")
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }
            if let progress = editing.inProgress(op) {
                section("In progress") {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            fieldLine("Holder", progress.holder)
                            Spacer(minLength: 8)
                            Picker("Rating", selection: Binding(get: { progress.rating }, set: { editing.setRating(op, $0) })) {
                                ForEach(DeliveryRating.allCases, id: \.self) { Text(Self.ratingWord($0)).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .accessibilityIdentifier("task-rating-\(op)")
                        }
                        Text(progress.planned).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Fields

    private func fieldEditors(_ node: TaskSet.Node, op: Int, fields: [TaskSet.Field], _ editing: TaskEditActions) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(fields, id: \.self) { field in
                let editor = "\(node.id)|\(field.rawValue)"
                TaskFieldEditor(field: field, value: Self.value(field, of: node), optional: node.origin == .edit,
                                edited: node.reviewEdited.contains(field),
                                commit: { editing.setField(op, field, Self.committed($0, field, origin: node.origin)) },
                                revert: { editing.revert(op, field) }, onFocus: { onFieldFocus(editor, $0) })
                    // Its own identity across every commit: the set republishes, the editor stays,
                    // and with it the draft and the keyboard focus.
                    .id(editor)
            }
        }
    }

    /// What review can edit on each kind of task (spec §7.3): all of a new task, a follow-up's
    /// title and description, the fields an edit's `FieldSet` carries; nothing on a reopen or a
    /// task the plan only names.
    static func editableFields(_ node: TaskSet.Node) -> [TaskSet.Field] {
        switch node.origin {
        case .new: TaskSet.Field.allCases
        case .followUp: [.title, .description, .estimate]
        case .edit: [.title, .description, .acceptance, .priority, .estimate]
        case .reopen, .existing: []
        }
    }

    /// The field as the plan (with review edits) has it; an edit's are what it sets, nil where it
    /// leaves the task's own.
    static func value(_ field: TaskSet.Field, of node: TaskSet.Node) -> String? {
        if node.origin == .edit {
            return switch field {
            case .title: node.edits?.title
            case .description: node.edits?.description
            case .acceptance: node.edits?.acceptance
            case .priority: node.edits?.priority.map(String.init)
            case .estimate: node.edits?.estimateMinutes.map(String.init)
            case .labels, .type: nil
            }
        }
        return switch field {
        case .title: node.title
        case .description: node.description
        case .acceptance: node.acceptance
        case .priority: node.priority.map(String.init)
        case .estimate: node.estimateMinutes.map(String.init)
        case .labels: node.labels.joined(separator: ", ")
        case .type: node.type
        }
    }

    /// A draft as `setField` takes it: an empty field on an edit leaves the task's own value
    /// (nil), and an empty acceptance is none.
    static func committed(_ draft: String?, _ field: TaskSet.Field, origin: TaskSet.Origin) -> String? {
        guard let draft else { return nil }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, origin == .edit || field == .acceptance || field == .estimate { return nil }
        return draft
    }

    /// "Also drops 3 dependencies, 1 link and 1 follow-up": `blocks` edges are dependencies,
    /// parent-child and related edges links. Nil when the drop takes nothing else.
    static func cascadeLine(dependencies: Int, links: Int = 0, followUps: Int) -> String? {
        func count(_ n: Int, _ one: String, _ many: String) -> String? { n > 0 ? "\(n) \(n == 1 ? one : many)" : nil }
        let parts = [count(dependencies, "dependency", "dependencies"), count(links, "link", "links"),
                     count(followUps, "follow-up", "follow-ups")].compactMap { $0 }
        guard let last = parts.last else { return nil }
        return "Also drops " + (parts.count == 1 ? last : parts.dropLast().joined(separator: ", ") + " and " + last)
    }

    /// An edit or a reopen drops a change to a task that stays, not a task.
    static func dropWords(_ origin: TaskSet.Origin) -> (button: String, help: String, question: String) {
        switch origin {
        case .edit, .reopen: ("Drop This Change…", "Leave this change out of the release", "Drop the change to")
        default: ("Drop Task…", "Leave this task out of the release", "Drop")
        }
    }

    /// "Ready at triage · now in progress (BlueFalcon)": the plan's status beside the live one.
    static func driftStatusLine(planned: TaskSet.Status, live: Precondition?) -> String? {
        guard let live else { return nil }
        let now = switch live.status {
        case "in_progress": "in progress"
        case "closed": "done"
        default: live.status.replacingOccurrences(of: "_", with: " ")
        }
        return "\(statusWord(planned)) at triage · now \(now)" + (live.assignee.map { " (\($0))" } ?? "")
    }

    /// Which group a dropped edge is listed in, seen from `id`.
    static func group(of edge: TaskSet.Edge, at id: String) -> LinkGroup {
        switch edge.kind {
        case .blocks: edge.from == id ? .dependsOn : .neededBy
        case .parentChild: edge.from == id ? .childOf : .parentOf
        case .related: .related
        }
    }

    // MARK: - Links

    /// Depends on, Needed by, Child of, Parent of, Related to: the five ways a task links to
    /// another, and the edge each adds (`edge(_:this:other:)`).
    enum LinkGroup: String, CaseIterable, Identifiable {
        case dependsOn = "Depends on", neededBy = "Needed by", childOf = "Child of", parentOf = "Parent of", related = "Related to"
        var id: Self { self }
    }

    func items(_ group: LinkGroup, of id: String) -> [TaskSet.Node] {
        switch group {
        case .dependsOn: set.dependsOn(id)
        case .neededBy: set.neededBy(id)
        case .childOf: set.parents(id)
        case .parentOf: set.children(id)
        case .related: set.related(id)
        }
    }

    /// The edge a link in `group` between `this` and `other` is: `from` depends on `to` for
    /// `.blocks`, and is the child of it for `.parentChild` (`TaskSet.parents`).
    static func edge(_ group: LinkGroup, this: String, other: String) -> (from: String, to: String, kind: EdgeKind) {
        switch group {
        case .dependsOn: (this, other, .blocks)
        case .neededBy: (other, this, .blocks)
        case .childOf: (this, other, .parentChild)
        case .parentOf: (other, this, .parentChild)
        case .related: (this, other, .related)
        }
    }

    /// The set's live edges a listed link stands for; a related link either way round.
    static func edges(_ group: LinkGroup, this: String, other: String, in set: TaskSet) -> [TaskSet.Edge] {
        let e = edge(group, this: this, other: other)
        return set.edges.filter { edge in
            guard !edge.isDropped, edge.kind == e.kind else { return false }
            return (edge.from == e.from && edge.to == e.to) || (e.kind == .related && edge.from == e.to && edge.to == e.from)
        }
    }

    @ViewBuilder private func links(_ node: TaskSet.Node) -> some View {
        let editing = node.isDropped ? nil : editing
        let groups = LinkGroup.allCases.map { ($0, items($0, of: node.id)) }.filter { editing != nil || !$0.1.isEmpty }
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(groups, id: \.0) { group, items in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(group.rawValue).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 84, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(items) { item in
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    linkButton(item.id, title: item.title)
                                    if let editing, let op = Self.edges(group, this: node.id, other: item.id, in: set)
                                        .lazy.compactMap(editing.edgeOp).first {
                                        Spacer(minLength: 4)
                                        Button { editing.removeEdge(op) } label: { Image(systemName: "minus.circle") }
                                            .buttonStyle(.borderless)
                                            .help("Remove this link")
                                            .accessibilityLabel("Remove \(group.rawValue.lowercased()) \(item.title)")
                                            .accessibilityIdentifier("task-link-remove-\(op)")
                                    }
                                }
                            }
                            if let editing {
                                ForEach(set.edges.filter { $0.isDropped && ($0.from == node.id || $0.to == node.id)
                                    && Self.group(of: $0, at: node.id) == group }, id: \.self) { edge in
                                    droppedLink(edge, from: node.id, editing)
                                }
                                addLink(group, node: node, existing: Set(items.map(\.id)), editing)
                            }
                        }
                    }
                }
            }
        }
    }

    /// A link the review dropped, struck through: Restore when both its tasks are still in the
    /// plan (a dropped task's links come back with it).
    private func droppedLink(_ edge: TaskSet.Edge, from id: String, _ editing: TaskEditActions) -> some View {
        let other = edge.from == id ? edge.to : edge.from
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            linkButton(other, title: title(of: other), tint: .secondary, struck: true)
            Spacer(minLength: 4)
            if let op = editing.restorableEdge(edge, in: set) {
                Button("Restore") { editing.restoreEdge(op) }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Put this link back in the plan")
                    .accessibilityIdentifier("task-link-restore-\(op)")
            }
        }
    }

    /// The group's "+": a searchable picker over the plan's tasks and the graph's, and the
    /// reason under the group when the add is refused.
    private func addLink(_ group: LinkGroup, node: TaskSet.Node, existing: Set<String>, _ editing: TaskEditActions) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { picking = group } label: { Image(systemName: "plus.circle") }
                .buttonStyle(.borderless)
                .help("Add a task to “\(group.rawValue)”")
                .accessibilityLabel("Add to \(group.rawValue)")
                .accessibilityIdentifier("task-link-add-\(group)")
                .popover(isPresented: Binding(get: { picking == group }, set: { if !$0 { picking = nil } }), arrowEdge: .leading) {
                    TaskLinkPicker(candidates: editing.linkCandidates(in: set).filter { $0.id != node.id && !existing.contains($0.id) },
                                   shownID: { Self.shownID(of: $0, in: set, previous: nil) }) { other in
                        picking = nil
                        let e = Self.edge(group, this: node.id, other: other)
                        linkErrors[group] = editing.addEdge(from: e.from, to: e.to, kind: e.kind)?.message
                    }
                }
            if let error = linkErrors[group] {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("task-link-error-\(group)")
            }
        }
    }

    private func linkButton(_ target: String, title: String, tint: Color? = nil, struck: Bool = false) -> some View {
        let shown = Self.shownID(of: target, in: set, previous: previous)
        return Button { onSelect(target) } label: {
            (Text(title).font(.callout) + Text(shown.map { "  " + $0 } ?? "").font(.caption.monospaced()).foregroundColor(.secondary))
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

    /// A linked task's id as a person sees it (`TaskItemStyle.shownID`), from the plan or the
    /// earlier set; nil for a task not yet created.
    static func shownID(of target: String, in set: TaskSet, previous: TaskSet?) -> String? {
        if let node = set.node(target) ?? previous?.node(target) { return TaskItemStyle.shownID(node) }
        return target.hasPrefix("new:") ? nil : target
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
    /// review drop, drift, and its status. A follow-up names its task by title, from `set` (or
    /// `previous`, the set a diff was taken against).
    static func badges(_ node: TaskSet.Node, in set: TaskSet, previous: TaskSet? = nil) -> [(text: String, color: Color)] {
        let named = origin(node.origin) { title(of: $0, in: set, previous: previous) }
        var out: [(text: String, color: Color)] = [(named, .secondary)]
        switch node.tone {
        case .none: break
        case .added: out.append(("Added", TaskChangeTone.added))
        case .removed: out.append(("Removed", TaskChangeTone.removed))
        case .changed: out.append(("Changed", TaskChangeTone.changed))
        case .revised: out.append(("Revised", .purple))
        }
        if node.isDropped { out.append(("Dropped in review", .red)) }
        if node.isAgentBlocked { out.append(("Blocked", BlockedSection.tint)) }
        switch node.drift {
        case nil, .holds?: break
        case .drifted?: out.append(("Drifted", .orange))
        case .impossible?: out.append(("Can't apply", .red))
        }
        out.append((statusWord(node.status), .secondary))
        return out
    }

    // MARK: - Estimate

    /// The estimate badge (spec §9.1). Released with a swarm running, the snapshot's (its elapsed and
    /// actual too); with none, the task's own estimate and, once done, the actual its swarms logged
    /// (`actuals`); before release, the task's own, a stand-in ("~?") when the review simulated one.
    static func etaBadge(_ node: TaskSet.Node, snapshot: ETASnapshot?, review: ETAResult?, actuals: TaskActuals? = nil,
                         now: Date) -> ETAFormat.Badge? {
        if let snapshot { return snapshot.badge(node, now: now) }
        guard !node.isDropped else { return nil }
        let actual = node.status == .done ? actuals?.actual(node.taskID) : nil
        let badge = estimateBadge(node, isFallback: TaskETA.isFallback(node, snapshot: nil, review: review), actual: actual)
        return badge.text.isEmpty ? nil : badge
    }

    /// A fallback reads "~?" whatever its number, so any stands in for the one it lacks.
    private static func estimateBadge(_ node: TaskSet.Node, isFallback: Bool, actual: Double? = nil) -> ETAFormat.Badge {
        ETAFormat.badge(estimate: node.estimateMinutes ?? (isFallback ? 0 : nil), isFallback: isFallback, elapsed: nil, actual: actual)
    }

    /// The Estimate section's label and value lines: the estimate (unless the review's field editor
    /// already holds it), elapsed, actual, and the projected start and finish as clock times.
    static func estimateLines(_ node: TaskSet.Node, eta: TaskETA, estimateIsEditable: Bool) -> [(label: String, value: String)] {
        var out: [(label: String, value: String)] = []
        if !estimateIsEditable, !node.isDropped {
            let text = estimateBadge(node, isFallback: TaskETA.isFallback(node, snapshot: eta.snapshot, review: eta.review)).text
            if !text.isEmpty { out.append(("Estimate", text)) }
        }
        // Elapsed only while a swarm runs the task; the actual from its logs after that too.
        if node.status == .inProgress, let elapsed = eta.snapshot?.actuals.elapsed(node.taskID, now: eta.now)
            .flatMap(ETAFormat.wholeMinutes) {
            out.append(("Elapsed", "\(elapsed)m"))
        }
        if node.status == .done, let actual = (eta.snapshot?.actuals ?? eta.actuals)?.actual(node.taskID)
            .flatMap(ETAFormat.wholeMinutes) {
            out.append(("Actual", "\(actual)m"))
        }
        if let result = eta.result, node.status != .done {
            func clock(_ minutes: Double) -> String { ETAFormat.clock(eta.origin.addingTimeInterval(minutes * 60)) }
            // A running task has started; only when it will finish is projected.
            if node.status != .inProgress, let start = result.start[node.id] { out.append(("Starts", "≈ \(clock(start))")) }
            if let finish = result.finish[node.id] { out.append(("Finishes", "≈ \(clock(finish))")) }
        }
        return out
    }

    /// The task's estimate history, oldest first, one row per change.
    static func historyRows(_ node: TaskSet.Node, eta: TaskETA) -> [String] {
        eta.history.filter { $0.task == node.taskID }.map(TaskETA.historyRow)
    }

    /// `title` names a task by id: a follow-up's reads "Follow-up on Font menu", never an id.
    static func origin(_ origin: TaskSet.Origin, title: (String) -> String) -> String {
        switch origin {
        case .new: "New"
        case .followUp(let of): "Follow-up on \(title(of))"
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

    static func delivery(_ d: Delivery) -> String { "\(ratingWord(d.rating)): \(d.reason)" }

    /// A drifted task's send-back note to start from: the drift's reason and the suggested rating.
    static func sendBackNote(reason: String, suggested: DeliveryRating?) -> String {
        let reason = reason.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        return "Drifted: \(reason)." + (suggested.map { " Suggested: \(ratingWord($0))" } ?? "")
    }

    static func ratingWord(_ rating: DeliveryRating) -> String {
        switch rating {
        case .clarifying: "Clarifying"
        case .scopeChange: "Scope change"
        case .invalidating: "Invalidating"
        }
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

// MARK: - Review editing

/// One review field (spec §7.3). Commits when it loses focus, on Return in a one-line field, or on
/// ⌘↩ — never per keystroke, so each commit is one undo step. Description and acceptance are
/// Markdown, with a preview.
private struct TaskFieldEditor: View {
    let field: TaskSet.Field
    let value: String?
    /// An edit's field, where blank leaves the task's own value.
    let optional: Bool
    let edited: Bool
    let commit: (String?) -> ReviewEditError?
    let revert: () -> Void
    /// Took the keyboard, with how to commit now (`save`), or gave it up (nil).
    let onFocus: ((() -> Bool)?) -> Void

    @State private var draft: TaskFieldDraft
    @State private var error: String?
    @State private var preview = false
    @FocusState private var focused: Bool

    init(field: TaskSet.Field, value: String?, optional: Bool, edited: Bool, commit: @escaping (String?) -> ReviewEditError?,
         revert: @escaping () -> Void, onFocus: @escaping ((() -> Bool)?) -> Void) {
        self.field = field; self.value = value; self.optional = optional; self.edited = edited
        self.commit = commit; self.revert = revert; self.onFocus = onFocus
        _draft = State(initialValue: TaskFieldDraft(value))
    }

    private var isMarkdown: Bool { field == .description || field == .acceptance }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(TaskEditActions.name(field).uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if isMarkdown {
                    Button(preview ? "Edit" : "Preview") {
                        if !preview { save() }
                        preview.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .accessibilityIdentifier("task-field-preview-\(field.rawValue)")
                }
            }
            control
            if edited {
                HStack(spacing: 6) {
                    Text("Edited in review").font(.caption2).foregroundStyle(.secondary)
                    Button("Revert") {
                        // What is typed goes, and so does the keyboard: a focus loss after this
                        // must not commit the old words over the reverted value.
                        error = nil
                        draft.discard()
                        focused = false
                        revert()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .help("Put back the plan's own \(TaskEditActions.name(field).lowercased())")
                    .accessibilityIdentifier("task-field-revert-\(field.rawValue)")
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("task-field-error-\(field.rawValue)")
            }
        }
        .onChange(of: value) { _, new in draft.valueChanged(to: new, focused: focused) }
        .onChange(of: focused) { _, now in
            onFocus(now ? { save() } : nil)
            if !now { save() }
        }
        .onDisappear {
            if focused { onFocus(nil) }
            save()
        }
        .listsShortcuts(focused ? [ShortcutItem("Save \(TaskEditActions.name(field))", .return)] : [])
        .background {
            // ⌘↩ while this field has the keyboard; the review bar gives up Release's ⌘↩ meanwhile.
            if focused {
                Button("Commit") { save() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var control: some View {
        switch field {
        case .priority:
            Picker("Priority", selection: Binding(get: { value.flatMap { Int($0) } },
                                                  set: { error = commit($0.map(String.init))?.message })) {
                if optional { Text("Unchanged").tag(Int?.none) }
                ForEach(0...4, id: \.self) { Text("P\($0)").tag(Int?.some($0)) }
            }
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .accessibilityIdentifier("task-field-priority")
        case .estimate:
            HStack(spacing: 6) {
                TextField(optional ? "Unchanged" : "Minutes", text: $draft.text)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .frame(width: 90)
                    .focused($focused)
                    .onSubmit { save() }
                    .accessibilityIdentifier("task-field-estimate")
                Text("min").font(.caption).foregroundStyle(.secondary)
            }
        case .description, .acceptance:
            if preview {
                Text(TaskInspector.markdown(draft.text)).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
            } else {
                TextEditor(text: $draft.text)
                    .font(.callout)
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 64, maxHeight: 180)
                    .overlay(alignment: .topLeading) {
                        if draft.text.isEmpty && !focused {
                            Text(optional ? "Unchanged" : "None").font(.callout).foregroundStyle(.tertiary)
                                .padding(.leading, 5).allowsHitTesting(false)
                        }
                    }
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    .accessibilityIdentifier("task-field-\(field.rawValue)")
            }
        default:
            TextField(optional ? "Unchanged" : TaskEditActions.name(field), text: $draft.text)
                .textFieldStyle(.roundedBorder)
                .font(.callout)
                .focused($focused)
                .onSubmit { save() }
                .accessibilityIdentifier("task-field-\(field.rawValue)")
        }
    }

    /// True when nothing is left uncommitted; false when the commit was refused (`error` says why).
    @discardableResult
    private func save() -> Bool {
        guard draft.isPending else { return true }
        error = commit(draft.text)?.message
        if error == nil { draft.committed() }
        return error == nil
    }
}

/// A link group's "+": the plan's tasks and the graph's, searched by title or id. Return picks the first.
private struct TaskLinkPicker: View {
    let candidates: [(id: String, title: String)]
    /// The id a person sees for a candidate; nil for a task not yet created.
    let shownID: (String) -> String?
    let onPick: (String) -> Void

    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let shown = TaskInspector.linkMatches(candidates, query: query)
        VStack(alignment: .leading, spacing: 6) {
            TextField("Search by title or id", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .onSubmit { if let first = shown.first { onPick(first.id) } }
                .accessibilityIdentifier("task-link-search")
            if shown.isEmpty {
                Text("No tasks match.").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(shown, id: \.id) { candidate in
                            Button { onPick(candidate.id) } label: {
                                HStack(spacing: 8) {
                                    Text(candidate.title).font(.callout).lineLimit(1)
                                    Spacer(minLength: 8)
                                    if let shown = shownID(candidate.id) {
                                        Text(shown).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .padding(.vertical, 4)
                                .padding(.horizontal, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("task-link-pick-\(candidate.id)")
                        }
                    }
                }
                .frame(height: min(CGFloat(shown.count) * 26, 240))
            }
        }
        .padding(10)
        .frame(width: 320)
        .onAppear { searching = true }
    }
}

/// The drop's confirmation (spec §7.2): what goes with the task, before anything does.
struct TaskDropConfirmation: View {
    let editing: TaskEditActions
    let node: TaskSet.Node
    var onDone: () -> Void

    private static let listed = 8

    var body: some View {
        let preview = node.opIndex.map(editing.dropPreview) ?? TaskEditActions.DropPreview()
        let lines = preview.all
        VStack(alignment: .leading, spacing: 8) {
            Text("\(TaskInspector.dropWords(node.origin).question) “\(node.title)”?").font(.headline).fixedSize(horizontal: false, vertical: true)
            Text(TaskInspector.cascadeLine(dependencies: preview.dependencies.count, links: preview.links.count,
                                           followUps: preview.followUps.count)
                 ?? "Nothing else goes with it.")
                .font(.callout)
                .accessibilityIdentifier("task-drop-cascade")
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.prefix(Self.listed).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if lines.count > Self.listed {
                        Text("and \(lines.count - Self.listed) more").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Restore brings it all back.").font(.caption).foregroundStyle(.tertiary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onDone).keyboardShortcut(.cancelAction)
                Button("Drop", role: .destructive) {
                    if let op = node.opIndex { editing.drop(op) }
                    onDone()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("task-drop-confirm")
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 300)
    }
}

extension TaskInspector {
    /// Candidates whose title or id contains the query, ignoring case; all of them for none.
    static func linkMatches(_ candidates: [(id: String, title: String)], query: String) -> [(id: String, title: String)] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return candidates }
        return candidates.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) }
    }

    /// Markdown as the preview shows it: inline marks, the line breaks kept.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// A review field's text and what it last agreed with the plan on. A change to the plan's value
/// (a revert, an undo, a redo) replaces the text unless the human has typed since, even while
/// the field has the keyboard, so the next focus loss can't put the old words back.
struct TaskFieldDraft: Equatable {
    var text: String
    /// The plan's value as this field last saw it, or the text it last committed.
    private(set) var agreed: String

    init(_ value: String?) { text = value ?? ""; agreed = text }

    /// Typed and not yet committed.
    var isPending: Bool { text != agreed }

    mutating func valueChanged(to value: String?, focused: Bool) {
        let new = value ?? ""
        if !focused || !isPending { text = new }
        agreed = new
    }

    /// The text landed: it is what the plan says now, whatever form the plan keeps it in.
    mutating func committed() { agreed = text }

    mutating func discard() { text = agreed }
}
