import FleetKit
import IntakeKit
import SwiftUI

/// The task inspector's "Architecture" section (plan architecture view, spec §4): the plan's
/// `fd-arch` blocks drawn compactly (no title, the filter on its own line, every row open) with a
/// "This task | Whole plan" switch. "This task" keeps the entries the task cites and their
/// ancestors; a task that cites nothing says so, with the switch still offering Whole plan.
/// Shown only when the plan has a block (`TaskInspector` asks `body(of:)`).
struct ArchInspectorSection: View {
    let refs: [String]
    let taskID: String
    let chips: [String: [ArchTaskChip]]
    let onSelect: (String) -> Void
    @StateObject private var model: ArchViewModel
    @State private var wholePlan = false

    /// The body text of every `fd-arch` block of `plan`, joined; nil when the plan has none.
    static func body(of plan: String?) -> String? {
        guard let plan else { return nil }
        let blocks = ArchBlock.blocks(in: plan)
        return blocks.isEmpty ? nil : blocks.map(\.body).joined(separator: "\n")
    }

    init(body: String, refs: [String], taskID: String, chips: [String: [ArchTaskChip]] = [:], onSelect: @escaping (String) -> Void = { _ in }) {
        self.refs = refs; self.taskID = taskID; self.chips = chips; self.onSelect = onSelect
        _model = StateObject(wrappedValue: ArchViewModel(body: body, style: .inspector, scope: Set(refs)))
    }

    /// What the section shows: the task's own entries, the whole plan, or (a task that cites nothing) the line saying so.
    enum Mode: Equatable {
        case scoped(Set<String>)
        case wholePlan
        case citesNothing

        static func of(refs: [String], wholePlan: Bool) -> Mode {
            wholePlan ? .wholePlan : refs.isEmpty ? .citesNothing : .scoped(Set(refs))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("ARCHITECTURE").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Picker("Architecture scope", selection: $wholePlan) {
                    Text("This task").tag(false)
                    Text("Whole plan").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                .accessibilityIdentifier("arch-scope")
            }
            if Mode.of(refs: refs, wholePlan: wholePlan) == .citesNothing {
                Text("This task cites no entries.").font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("arch-no-refs")
            } else {
                ArchOutlineView(model: model)
            }
        }
        .onAppear(perform: sync)
        .onChange(of: wholePlan) { _, _ in sync() }
        .onChange(of: taskID) { _, _ in wholePlan = false; model.state.clear(); sync() }
        .onChange(of: refs) { _, _ in sync() }
        .onChange(of: chips) { _, _ in sync() }
    }

    /// The model follows the switch, the task and the plan's chips.
    private func sync() {
        model.state.scope = wholePlan ? nil : Set(refs)
        model.taskChips = chips
        model.onSelectTask = onSelect
    }
}
