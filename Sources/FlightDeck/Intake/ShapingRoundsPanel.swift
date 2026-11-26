import IntakeKit
import SwiftUI

/// The Rounds editor of an intake that is already shaping, as its inspector shows it: the
/// saved config, or the unsaved edit the service holds (`IntakeService.roundConfigDrafts`),
/// with Save and Revert. Editable while a round runs too, except the stage running now and those
/// done (`ShapingEdit.lockedStages`): a change applies from the next round, because the runner
/// reads the config before each one — and a play pressed over an unsaved edit saves it first
/// (`IntakeService.send`), so the round it starts runs what the panel shows.
struct ShapingRoundsPanel: View {
    @ObservedObject var service: IntakeService
    let intake: Intake
    /// The section a round's stack opened the inspector on (`RoundConfigEditor.highlight`).
    var highlight: RoundsSection?
    /// The picked stage and chip, shared with the main view (`RoundConfigEditor.selection`).
    var selection: Binding<RoundTimeline.Selection?>?
    var onPickRound: ((RoundChipModel) -> Void)?

    var body: some View {
        if let saved = intake.roundConfig {
            let editing = service.roundConfigEditing(intake.id)
            let draft = service.roundConfigDrafts[intake.id]
            let shaping = service.shapingEdit(intake.id)
            VStack(alignment: .leading, spacing: 12) {
                Text(Self.statusLine(editing: editing, unsaved: draft != nil, running: shaping.running))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("rounds-status")
                if let refusal = service.roundConfigRefusals[intake.id] {
                    Text(refusal)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("rounds-refusal")
                }
                if draft != nil, editing == .editable {
                    HStack(spacing: 8) {
                        Spacer()
                        Button("Revert") { [service, id = intake.id] in service.setRoundConfigDraft(id, nil) }
                            .accessibilityIdentifier("rounds-revert")
                        // No ⌘S: the plan editor beside this panel is where a save chord would
                        // be expected to land.
                        Button("Save") { [service, id = intake.id] in service.commitRoundConfigDraft(id) }
                            .accessibilityIdentifier("rounds-save")
                    }
                }
                RoundConfigEditor(preset: intake.chosenPreset ?? .featurePlan,
                                  config: Binding(get: { draft ?? saved },
                                                  set: { [service, id = intake.id] in service.setRoundConfigDraft(id, $0) }),
                                  available: service.availableModels(project: intake.projectPath),
                                  accounts: service.planningAccountMenus(project: intake.projectPath),
                                  shaping: shaping, readOnly: editing == .readOnly,
                                  recheck: .init(isRunning: service.isDetectingAgents) { [service] in _ = service.recheckAgents() },
                                  highlight: highlight,
                                  tape: service.tapes[intake.id], starting: Self.starting(service.pending[intake.id]),
                                  selection: selection, onPickRound: onPickRound)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inspector-rounds-shaping")
        }
    }

    /// The round a play just asked for, live on the timeline before the runner writes it — as
    /// the live card's header already shows it.
    static func starting(_ pending: PendingStart?) -> PlannedRound? {
        if case .round(let round)? = pending?.kind { return round }
        return nil
    }

    /// The line over the panel: why it is locked, or when an edit takes effect.
    /// `running`: the stage a round is running now, whose agents can't change until it ends.
    static func statusLine(editing: DetailLayout.RoundsEditing, unsaved: Bool, running: Stage? = nil) -> String {
        switch editing {
        case .readOnly: unsaved ? "\(IntakeService.pauseToEdit) Your unsaved changes are kept." : IntakeService.pauseToEdit
        case .editable:
            (unsaved ? "Unsaved. Changes apply from the next round; pressing play saves them."
                     : "Changes apply from the next round.")
                + (running.map { " \(stageName($0)) is running, so its agents can't change." } ?? "")
        }
    }

    /// The stage as a whole, without a round's number ("Refine", not "Refine 2").
    static func stageName(_ stage: Stage) -> String {
        switch stage {
        case .refine: "Refine"
        case .polish: "Polish"
        default: stage.versionName(round: 1)
        }
    }
}
