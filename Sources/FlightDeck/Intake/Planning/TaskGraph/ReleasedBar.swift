import IntakeKit
import SwiftUI

/// The bar under the task views once a release has run (spec §7.1): the steps it applied, its
/// error for a partial release, and its delivery warnings in a disclosure; **Run Tasks…** and
/// **Dismiss**, the intake's way off the list; and the gauge of where its tasks stand now.
struct ReleasedBar: View {
    let record: ReleaseRecord?
    /// Where the released tasks stand (`TaskSet.statusCounts`); empty hides the gauge.
    var counts: [TaskSet.Status: Int] = [:]
    /// The swarm's ETA, drawn under the gauge (`ETACoordinator.snapshots`).
    var eta: ETASnapshot?
    /// How the keyboard reaches Dismiss (`DetailLayout.primaryKey`): none for a partial release,
    /// so a stray Return can't put a half-written release out of sight.
    let primaryKey: DetailLayout.PrimaryKey
    /// Opens the launch sheet for the released tasks; nil hides the button.
    var onRunTasks: (([String]) -> Void)?
    /// Takes a partial release back to review to fix what stopped it and release the rest
    /// (`IntakeService.resumeRelease`); nil hides the button, as on a full release.
    var onFinishRelease: (() -> Void)?
    let onDismiss: () -> Void

    @State private var showsWarnings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsWarnings, let warnings = record?.warnings, !warnings.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(warnings, id: \.self) { warning in
                            Text(warning).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            if let error = record?.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .accessibilityIdentifier("released-bar-error")
            }
            if counts.values.contains(where: { $0 > 0 }) {
                TaskGauge(counts: counts, eta: eta)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
            }
            HStack(spacing: 8) {
                if let record {
                    Text("\(record.appliedSteps) step\(record.appliedSteps == 1 ? "" : "s") applied")
                        .accessibilityIdentifier("released-bar-steps")
                    if !record.warnings.isEmpty {
                        Text("·").foregroundStyle(.tertiary)
                        Button { showsWarnings.toggle() } label: {
                            Label("Delivery warnings (\(record.warnings.count))",
                                  systemImage: showsWarnings ? "chevron.down" : "chevron.up")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("released-bar-warnings")
                    }
                }
                Spacer(minLength: 8)
                if let record, let onRunTasks, !record.idMap.isEmpty {
                    Button("Run Tasks…") { onRunTasks(record.idMap.values.sorted()) }
                        .accessibilityIdentifier("intake-run-tasks")
                }
                if let onFinishRelease {
                    Button("Fix and Finish Release", action: onFinishRelease)
                        .help("Back to review, keeping the tasks already made: fix what stopped the release, then release the rest.")
                        .accessibilityIdentifier("released-bar-finish-release")
                }
                dismissButton
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("released-bar")
    }

    @ViewBuilder
    private var dismissButton: some View {
        // Not destructive: Dismiss archives a released intake (`dismissReleased`), so Show
        // Archived lists it and ⌘Z brings it back.
        let button = Button("Dismiss", action: onDismiss)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("intake-primary-action")
        switch primaryKey {
        case .defaultAction: button.screenShortcut("Dismiss", .defaultAction)
        case .commandReturn: button.screenShortcut("Dismiss", KeyboardShortcut(.return, modifiers: .command))
        case .none: button
        }
    }
}
