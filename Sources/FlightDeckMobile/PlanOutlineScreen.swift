import FleetKit
import SwiftUI

/// A plan's front door (spec §4.7): its sections with churn and note counts.
struct PlanOutlineScreen: View {
    let intake: UUID
    let checkpoint: Int?
    let flightControl: FlightControlModel
    @State private var plan: WireIntakePlan?
    @State private var failed = false
    @State private var query = ""

    var body: some View {
        List {
            if let plan {
                let counts = OutlineStyle.noteCounts(plan.notes, outline: plan.outline)
                ForEach(plan.outline.filter { query.isEmpty || $0.heading.localizedCaseInsensitiveContains(query) }, id: \.blockIndex) { s in
                    PlanOutlineRow(intake: intake, checkpoint: checkpoint, section: s, notes: counts[s.blockIndex])
                }
            } else if failed {
                Text("Couldn't load the plan.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .searchable(text: $query, prompt: "Find a section")
        .navigationTitle("Plan")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if let plan {
                HStack {
                    let pending = plan.notes.filter { !$0.consumed }.count
                    Text("\(pending) note\(pending == 1 ? "" : "s") for the next round").font(.footnote)
                    Spacer()
                    NavigationLink("Whole plan", value: IntakeRoute.reader(intake: intake, checkpoint: checkpoint, block: nil, changes: false))
                        .font(.footnote)
                }
                .padding(.horizontal, 16).padding(.vertical, 10).background(.bar)
            }
        }
        .task { load() }
        .intakePresence(id: intake, model: flightControl.detailModel(for: intake), flightControl: flightControl)
    }

    private func load() {
        flightControl.plan(intake, checkpoint: checkpoint, changes: false) { result in
            switch result {
            case .success(let p): plan = p
            case .failure: failed = true
            }
        }
    }
}

/// One section of the outline: its heading, how settled it is, its pending notes and its churn.
/// Opens the reader at the section. The outline screen and the release screen's Plan view share it.
struct PlanOutlineRow: View {
    let intake: UUID
    let checkpoint: Int?
    let section: WireSection
    let notes: Int?

    var body: some View {
        NavigationLink(value: IntakeRoute.reader(intake: intake, checkpoint: checkpoint, block: section.blockIndex, changes: false)) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(section.heading).font(.subheadline).lineLimit(1).padding(.leading, section.level > 2 ? 12 : 0)
                    if let sub = OutlineStyle.subline(section) {
                        Text(sub).font(.caption).foregroundStyle(section.diverging ? .orange : .secondary)
                    }
                }
                Spacer()
                if let n = notes {
                    Text("\(n)").font(.caption2.weight(.bold)).padding(.horizontal, 6)
                        // Black on solid yellow: yellow on a yellow wash vanished in light mode.
                        .background(Capsule().fill(Color.yellow)).foregroundStyle(.black)
                        .accessibilityLabel("\(n) note\(n == 1 ? "" : "s")")
                }
                ChurnGraph(churn: section.churn, amber: section.diverging)
            }
        }
    }
}

/// The release screen's Plan view (review and after release): the plan the tasks came from, as
/// its outline, in place of the task list. The Mac stops showing shaping once review starts, so
/// this is the phone's one way back to the plan from here on. `checkpoint` is the plan head the
/// detail named, which also keys the plan cache, so switching views does not fetch it again.
struct PlanOutlineSection: View {
    let intake: UUID
    let checkpoint: Int
    let flightControl: FlightControlModel
    let picker: AnyView
    @State private var plan: WireIntakePlan?
    @State private var failed = false

    var body: some View {
        Section {
            picker
            if let plan {
                let counts = OutlineStyle.noteCounts(plan.notes, outline: plan.outline)
                ForEach(plan.outline, id: \.blockIndex) { s in
                    PlanOutlineRow(intake: intake, checkpoint: checkpoint, section: s, notes: counts[s.blockIndex])
                }
                NavigationLink(value: IntakeRoute.reader(intake: intake, checkpoint: checkpoint, block: nil, changes: false)) {
                    Text("Whole plan").font(.subheadline).foregroundStyle(Color.accentColor)
                }
            } else if failed {
                Button { load() } label: {
                    Text("Couldn't load the plan. Retry").font(.subheadline)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        } header: {
            Text(plan.map { "Plan · \($0.roundName)" } ?? "Plan")
        } footer: {
            Text("Read only. The tasks were made from this plan.")
        }
        .task(id: checkpoint) { load() }
    }

    private func load() {
        failed = false
        flightControl.plan(intake, checkpoint: checkpoint, changes: false) { result in
            switch result {
            case .success(let p): plan = p
            case .failure: failed = true
            }
        }
    }
}

/// A section's churn, one small bar per round (spec §8.2): how many lines the agents changed in
/// it each round, amber while it is still diverging. The outline's row and the reader's heading
/// corner draw the same graph.
struct ChurnGraph: View {
    let churn: [Int]
    let amber: Bool

    var body: some View {
        let peak = max(churn.max() ?? 1, 1)
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(churn.enumerated()), id: \.offset) { _, v in
                RoundedRectangle(cornerRadius: 1).fill(amber ? Color.orange : Color.secondary)
                    .frame(width: 4, height: max(1, 14 * CGFloat(v) / CGFloat(peak)))
            }
        }
        .frame(height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Lines changed per round: \(churn.map(String.init).joined(separator: ", "))")
    }
}
