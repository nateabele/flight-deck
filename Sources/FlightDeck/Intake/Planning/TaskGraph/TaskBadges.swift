import AppKit
import IntakeKit
import SwiftUI

extension TaskViewState {
    /// Click semantics shared with the canvas: plain click selects one; ⌘/⇧-click toggles it in the selection.
    mutating func select(_ id: String, extend: Bool) {
        selectedEdge = nil
        if extend {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            focus = selection.contains(id) ? id : selection.first
        } else {
            selection = [id]
            focus = id
        }
    }
}

/// What the Board and Outline share with the canvas: status dot, badges, ghost and tone treatment.
enum TaskItemStyle {
    static func isStruck(_ node: TaskSet.Node) -> Bool { node.isDropped || node.tone == .removed }

    /// The id a person should see: the released id, an existing task's id, or nil for a task
    /// not yet created (its "New" badge already says so). Never the raw `new:` temp id.
    static func shownID(_ node: TaskSet.Node) -> String? {
        node.releasedID ?? (node.id.hasPrefix("new:") ? nil : node.id)
    }

    static func opacity(_ node: TaskSet.Node, dimmed: Bool) -> Double {
        (isStruck(node) ? 0.6 : 1) * (dimmed ? 0.25 : 1)
    }

    /// "fd-12 · P1 · task · held by x" without the labels, which the badges row has no room for;
    /// no id for a task not yet created.
    static func summary(_ node: TaskSet.Node) -> String {
        ([shownID(node)].compactMap { $0 } + TaskInspector.facts(node).filter { !$0.hasPrefix("labels:") }).joined(separator: " · ")
    }

    /// "title, id, status, wave n".
    static func accessibilityLabel(_ node: TaskSet.Node) -> String { TaskGraphCanvas.accessibilityLabel(node) }

    static var extending: Bool {
        NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift)
    }
}

struct StatusDot: View {
    let status: TaskSet.Status

    var body: some View {
        Circle().fill(TaskGraphCanvas.statusColor(status)).frame(width: 8, height: 8)
    }
}

/// The title, struck through for a dropped or removed task.
struct TaskTitleText: View {
    let node: TaskSet.Node

    var body: some View {
        Text(node.title).font(.system(size: 12, weight: .medium)).strikethrough(TaskItemStyle.isStruck(node)).lineLimit(2)
    }
}

/// The selection ring and tone outline around a card or row.
struct TaskItemBackground: ViewModifier {
    let node: TaskSet.Node
    let selected: Bool
    let focused: Bool

    func body(content: Content) -> some View {
        let tone = TaskGraphCanvas.outlineColor(node)
        let shape = RoundedRectangle(cornerRadius: 8)
        content
            .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
            .background(shape.fill((node.tone == .none ? nil : tone)?.opacity(0.12) ?? .clear))
            .overlay(shape.strokeBorder(tone ?? .primary.opacity(0.3),
                                        style: StrokeStyle(lineWidth: tone == nil ? 1 : 2, dash: node.origin == .existing ? [5, 3] : [])))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: focused ? 3 : 2)
                .padding(-3).opacity(selected || focused ? 1 : 0))
    }
}

extension View {
    func taskItem(_ node: TaskSet.Node, selected: Bool, focused: Bool) -> some View {
        modifier(TaskItemBackground(node: node, selected: selected, focused: focused))
    }
}

/// A small capsule: a status, a change, an origin.
struct TaskBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize()
    }
}
