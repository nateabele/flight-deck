import IntakeKit
import SwiftUI

/// Parent-child as an indented tree with disclosure triangles; the dependency counts sit on each row.
struct TaskOutlineView: View {
    let set: TaskSet
    @Binding var state: TaskViewState

    var body: some View {
        let dimmed = state.dimmed(set)
        let rows = TaskViewState.outline(set, collapsed: state.collapsed, showDropped: state.showDropped)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("Expand All") { state.collapsed = [] }
                Button("Collapse All") {
                    state.collapsed = Set(TaskViewState.outline(set, collapsed: [], showDropped: state.showDropped)
                        .filter(\.hasChildren).map(\.node.id))
                }
                Spacer()
                Text("\(set.nodes.count) tasks").font(.caption).foregroundStyle(.secondary)
            }
            .controlSize(.small)
            .padding(8)
            Divider()
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(rows, id: \.node.id) { row in
                        self.row(row.node, depth: row.depth, hasChildren: row.hasChildren, dimmed: dimmed.contains(row.node.id))
                    }
                }
                .padding(8)
            }
        }
        .accessibilityIdentifier("task-outline")
    }

    private func toggle(_ id: String) {
        if state.collapsed.contains(id) { state.collapsed.remove(id) } else { state.collapsed.insert(id) }
    }

    private func row(_ node: TaskSet.Node, depth: Int, hasChildren: Bool, dimmed: Bool) -> some View {
        let selected = state.selection.contains(node.id)
        let open = !state.collapsed.contains(node.id)
        return HStack(spacing: 8) {
            Group {
                if hasChildren {
                    Button { toggle(node.id) } label: {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(open ? "Collapse \(node.title)" : "Expand \(node.title)")
                } else {
                    Color.clear
                }
            }
            .frame(width: 14)
            StatusDot(status: node.status)
            TaskTitleText(node: node).frame(maxWidth: .infinity, alignment: .leading)
            Text(TaskInspector.statusWord(node.status)).font(.caption2).foregroundStyle(.secondary)
            Text(TaskItemStyle.summary(node)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            ForEach(Array(TaskInspector.badges(node).dropLast().enumerated()), id: \.offset) { _, badge in
                TaskBadge(text: badge.text, color: badge.color)
            }
            Text("Wave \(node.wave + 1)").font(.caption).foregroundStyle(.secondary)
            Text("⇠ \(set.dependsOn(node.id).count) / ⇢ \(set.neededBy(node.id).count)")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .padding(.trailing, 10)
        .padding(.leading, 8 + CGFloat(depth) * 18)
        .taskItem(node, selected: selected, focused: state.focus == node.id)
        .opacity(TaskItemStyle.opacity(node, dimmed: dimmed))
        .contentShape(Rectangle())
        .onTapGesture { state.select(node.id, extend: TaskItemStyle.extending) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TaskItemStyle.accessibilityLabel(node))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { state.select(node.id, extend: false) }
        .accessibilityAction(named: open ? "Collapse" : "Expand") { if hasChildren { toggle(node.id) } }
    }
}
