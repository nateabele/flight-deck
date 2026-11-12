import SwiftUI

/// A plan's `fd-arch` block in the phone's reader (plan architecture view, spec §4): the shared
/// viewer (`Sources/ArchView`) with its filter, change chips and open and close. The task chips
/// show which tasks cite an entry and select nothing on the phone.
struct ArchBlockCard: View {
    let archTasks: [String: [String]]
    @StateObject private var model: ArchViewModel

    init(body: String, archTasks: [String: [String]] = [:]) {
        self.archTasks = archTasks
        let model = ArchViewModel(body: body, style: .phone)
        model.taskChips = archTasks.mapValues { $0.map { ArchTaskChip(taskID: $0, label: $0) } }
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        ArchOutlineView(model: model)
    }
}
