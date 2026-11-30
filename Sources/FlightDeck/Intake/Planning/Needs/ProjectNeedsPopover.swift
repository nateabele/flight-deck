import IntakeKit
import SwiftUI

/// The project's Needs popover, from the swarm header's "N needs waiting": every open need that
/// blocks a task, whoever filed it. A need an `.allReady` swarm filed on a task no intake owns has
/// no Needs inspector to be settled from, so it is settled here, with the same rules: Mark met
/// runs the probe on every account that could run the tasks, Check again runs it without
/// writing, and Not needed takes a reason. Merging is left to an intake's inspector.
struct ProjectNeedsPopover: View {
    @ObservedObject var swarm: SwarmService
    /// Runs the actions and holds each need's last probe (`lastProbe`).
    @ObservedObject var service: IntakeService
    let project: String

    var body: some View {
        let _ = swarm.revision
        ProjectNeedsList(items: swarm.needItems(forProject: project), probes: service.lastProbe,
                         actions: Self.actions(service: service, swarm: swarm, project: project))
    }

    /// The row's actions at project level. A need closed here leaves the list at once.
    static func actions(service: IntakeService, swarm: SwarmService, project: String) -> NeedActions {
        let settled = { (item: NeedItem, result: NeedActions.Result) -> NeedActions.Result in
            if result == .met { swarm.needSettled(item.id, project: project) }
            return result
        }
        return NeedActions(
            open: { _ in },
            markMet: { item, note in settled(item, await service.markNeedMet(item, project: project, note: note)) },
            check: { await service.checkNeed($0, project: project) },
            notNeeded: { item, reason in settled(item, await service.markNeedNotNeeded(item, project: project, reason: reason)) },
            merge: { _, _ in .failed("Merge needs from a plan's Needs inspector.") },
            addNote: { await service.addNeedNote($0, project: project, note: $1) })
    }
}

/// The popover's content, apart from the services so a render can draw it.
struct ProjectNeedsList: View {
    let items: [NeedItem]
    let probes: [String: ProbeOutcome]
    let actions: NeedActions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(items.isEmpty ? "No needs waiting" : SwarmAnnotations.needsWaitingText(items.count))
                .font(.headline)
            if !items.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider() }
                            NeedRow(item: item, outcome: probes[item.id], mergeTargets: [],
                                    opensTasks: false, taskTitle: { $0 }, actions: actions)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(maxHeight: 480)
            }
        }
        .padding(14)
        .frame(width: 380)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project-needs")
    }
}
