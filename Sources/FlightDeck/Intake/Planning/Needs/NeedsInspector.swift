import IntakeKit
import SwiftUI

/// The Needs inspector mode (spec §5): the plan's human needs, unmet first, each with the ways to
/// settle it; met ones fold into a "Met (n)" section. The same list before and after release —
/// the service knows which a need's id belongs to.
struct NeedsInspector: View {
    let items: [NeedItem]
    /// The last probe each need ran, by need id (`IntakeService.lastProbe`).
    let probes: [String: ProbeOutcome]
    /// Whether the plan has a change set to read needs from yet.
    var planned = true
    /// Whether the plan is open to resolving needs: review (edits the amendments) and released
    /// (writes beads). Before that a probe can still be checked, nothing else.
    var resolvable = true
    /// A released plan's needs come from the live graph, which has not been read yet.
    var loading = false
    let taskTitle: (String) -> String
    let actions: NeedActions

    private var unmet: [NeedItem] { items.filter { !$0.isMet } }
    private var met: [NeedItem] { items.filter(\.isMet) }

    var body: some View {
        Group {
            if loading {
                ProgressView("Reading needs…").frame(maxWidth: .infinity).padding(.top, 40)
            } else if !planned {
                InspectorPlaceholder(title: "No Needs", message: "No tasks planned yet.")
            } else if items.isEmpty {
                InspectorPlaceholder(title: "No Needs", message: "No human needs in this plan.")
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    if !resolvable {
                        Text("Resolve needs once the plan reaches review.").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(Array(unmet.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider() }
                        NeedRow(item: item, outcome: probes[item.id], mergeTargets: unmet.filter { $0.id != item.id },
                                resolvable: resolvable, taskTitle: taskTitle, actions: actions)
                    }
                    if !met.isEmpty {
                        if !unmet.isEmpty { Divider() }
                        DisclosureGroup("Met (\(met.count))") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(met) { NeedMetRow(item: $0) }
                            }
                            .padding(.top, 6)
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector-needs")
    }
}
