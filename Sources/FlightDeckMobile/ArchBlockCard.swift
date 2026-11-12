import SwiftUI

/// A plan's `fd-arch` block in the phone's reader (plan architecture view, spec §4): the shared
/// viewer (`Sources/ArchView`) with its filter, change chips and open and close. The task chips
/// show which tasks cite an entry and select nothing on the phone.
///
/// The reader refreshes its plan in place, and SwiftUI keeps this card (and its model) while the
/// block keeps its index, so the card follows a new body and new chips itself rather than
/// showing the tree it was first made with. The model is made once, inside the `StateObject`.
struct ArchBlockCard: View {
    let source: String
    let archTasks: [String: [String]]
    @StateObject private var model: ArchViewModel

    init(body: String, archTasks: [String: [String]] = [:]) {
        source = body
        self.archTasks = archTasks
        _model = StateObject(wrappedValue: Self.makeModel(body, archTasks))
    }

    private static func chips(_ archTasks: [String: [String]]) -> [String: [ArchTaskChip]] {
        archTasks.mapValues { $0.map { ArchTaskChip(taskID: $0, label: $0) } }
    }

    private static func makeModel(_ body: String, _ archTasks: [String: [String]]) -> ArchViewModel {
        let model = ArchViewModel(body: body, style: .phone)
        model.taskChips = chips(archTasks)
        return model
    }

    var body: some View {
        ArchOutlineView(model: model)
            .onChange(of: source) { _, new in model.update(body: new) }
            .onChange(of: archTasks) { _, new in model.taskChips = Self.chips(new) }
    }
}
