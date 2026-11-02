import IntakeKit
import SwiftUI

/// Tasks in columns by status, each in dependency order. Cards select; they are not draggable.
struct TaskBoardView: View {
    let set: TaskSet
    @Binding var state: TaskViewState

    private static let columnWidth: CGFloat = 250

    var body: some View {
        let dimmed = state.dimmed(set)
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(TaskViewState.columns(set, showDropped: state.showDropped), id: \.0) { column, nodes in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(Self.title(column)).font(.headline)
                                Text("\(nodes.count)").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 4)
                            ScrollView {
                                LazyVStack(spacing: 8) {
                                    ForEach(nodes) { node in card(node, dimmed: dimmed.contains(node.id)).id(node.id) }
                                }
                                .padding(4)
                            }
                        }
                        .frame(width: Self.columnWidth)
                    }
                }
                .padding(12)
                .frame(maxHeight: .infinity, alignment: .top)
            }
            // Arrow keys and the inspector's links move the focus: its card comes into view.
            .onChange(of: state.focus) { _, id in if let id { proxy.scrollTo(id) } }
        }
        .accessibilityIdentifier("task-board")
    }

    static func title(_ column: TaskBoardColumn) -> String {
        switch column {
        case .ready: "Ready"
        case .blocked: "Blocked"
        case .inProgress: "In progress"
        case .done: "Done"
        case .deferred: "Deferred"
        }
    }

    private func card(_ node: TaskSet.Node, dimmed: Bool) -> some View {
        let selected = state.selection.contains(node.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                StatusDot(status: node.status).padding(.top, 4)
                TaskTitleText(node: node).frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(TaskItemStyle.summary(node)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 4) {
                ForEach(Array(TaskInspector.badges(node, in: set).dropLast().enumerated()), id: \.offset) { _, badge in
                    TaskBadge(text: badge.text, color: badge.color)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .taskItem(node, selected: selected, focused: state.focus == node.id)
        .opacity(TaskItemStyle.opacity(node, dimmed: dimmed))
        .contentShape(Rectangle())
        .onTapGesture { state.select(node.id, extend: TaskItemStyle.extending) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TaskItemStyle.accessibilityLabel(node))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { state.select(node.id, extend: false) }
    }
}

extension TaskBoardColumn: Hashable {}
