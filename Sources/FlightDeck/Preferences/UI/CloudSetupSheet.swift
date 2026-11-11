import SwiftUI

/// Settings → Cloud → Set Up… (spec §9): `CloudSetupModel`'s checklist, one row per step with
/// its state, what the check found, its automation and Skip. Shaped like `AddHostSheet`: a
/// title, the body, and the buttons along the bottom.
struct CloudSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: CloudSetupModel

    @State private var checking = false
    @State private var policyDiffExpanded: Bool

    /// `policyDiffExpanded` opens the policy diff from the start; only the render test sets it.
    init(model: CloudSetupModel, policyDiffExpanded: Bool = false) {
        self.model = model
        _policyDiffExpanded = State(initialValue: policyDiffExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up cloud machines")
                .font(.title2.bold())
            Text("Each check turns green as it passes. Skip anything you don't use: Tailscale (machines then use public mode), either cloud, or the test.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.steps, id: \.id) { step in
                        row(step)
                        if step.id != CloudSetupModel.StepID.allCases.last { Divider() }
                    }
                }
                .padding(.vertical, 4)
            }
            .accessibilityIdentifier("cloud-setup-steps")

            HStack {
                if checking {
                    ProgressView().controlSize(.small)
                    Text("Checking…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Check Again") { recheck() }
                    .disabled(checking)
                    .accessibilityIdentifier("cloud-setup-refresh")
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("cloud-setup-done")
            }
        }
        .padding(24)
        .frame(width: 560, height: 640)
        .task { recheck() }
        // A closed sheet stops reading the clipboard; a Connect already working finishes.
        .onDisappear {
            model.stopWatching()
            model.closeConnectRun()
        }
    }

    private func recheck() {
        checking = true
        Task {
            await model.refresh()
            checking = false
        }
    }

    // MARK: - One step

    @ViewBuilder
    private func row(_ step: CloudSetupModel.Step) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            icon(step)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(CloudSetupModel.title(step.id))
                        .foregroundStyle(step.skipped ? .secondary : .primary)
                    Spacer()
                    if !step.skipped, let action = step.action {
                        Button(action) { Task { await model.perform(step.id) } }
                            .controlSize(.small)
                            .disabled(step.state == .running)
                            .accessibilityIdentifier("cloud-step-action-\(step.id.rawValue)")
                    }
                    Button(step.skipped ? "Undo Skip" : "Skip") {
                        step.skipped ? model.unskip(step.id) : model.skip(step.id)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                    .disabled(step.state == .running)
                    .accessibilityIdentifier("cloud-step-skip-\(step.id.rawValue)")
                }
                if step.skipped {
                    Text("Skipped.").font(.caption).foregroundStyle(.secondary)
                } else {
                    if !step.detail.isEmpty {
                        Text(step.detail)
                            .font(.caption)
                            .foregroundStyle(step.state == .failed ? .red : .secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    extras(step)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud-step-\(step.id.rawValue)")
    }

    @ViewBuilder
    private func icon(_ step: CloudSetupModel.Step) -> some View {
        if step.skipped {
            Image(systemName: "minus.circle").foregroundStyle(.secondary)
        } else {
            switch step.state {
            case .running: ProgressView().controlSize(.mini)
            case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .pending: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
            }
        }
    }

    /// The Tailscale step's spinner panel and policy diff, and the Tools step's progress bar.
    @ViewBuilder
    private func extras(_ step: CloudSetupModel.Step) -> some View {
        switch step.id {
        case .tailscale:
            if let run = model.connectRun {
                connectPanel(run)
            } else {
                phasePanel
            }
            if let diff = model.policyDiff {
                policyDiffSection(diff)
            }
        case .tools where step.state == .running:
            if let progress = model.toolProgress {
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
                .accessibilityIdentifier("cloud-tools-progress")
            }
        default:
            EmptyView()
        }
    }

    /// The clipboard watch, or another wait, before any token is taken.
    @ViewBuilder
    private var phasePanel: some View {
        switch model.tailscalePhase {
        case .watching:
            spinnerPanel(title: "Watching the clipboard for an API access token",
                         detail: "Generate a token on the Tailscale page that opened, then copy it. Flight Deck reads only a value that starts with tskey-api-, clears it off the clipboard, uses it once and revokes it.") {
                Button("Stop Watching") { model.stopWatching() }
                    .accessibilityIdentifier("cloud-tailscale-stop")
            }
            .accessibilityIdentifier("cloud-tailscale-watching")
        case .working(let what):
            spinnerPanel(title: what, detail: nil) { EmptyView() }
                .accessibilityIdentifier("cloud-tailscale-working")
        case .idle, .connecting:
            EmptyView()
        }
    }

    /// Connect's checklist: everything the token pays for, ticked off as it happens and left
    /// up when it is done (revoking the token is the last item, not a fault) until Close.
    private func connectPanel(_ run: CloudSetupModel.ConnectRun) -> some View {
        let (title, tint): (String, Color) = switch run.outcome {
        case .running: ("Connecting with the token you copied", .accentColor)
        case .succeeded: ("Connected", .green)
        case .stopped: ("Connect stopped", .red)
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                switch run.outcome {
                case .running: ProgressView().controlSize(.regular)
                case .succeeded: Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
                case .stopped: Image(systemName: "xmark.octagon.fill").font(.title).foregroundStyle(.red)
                }
                Text(title).font(.headline)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(run.items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        checkIcon(item.state)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.callout)
                                .foregroundStyle(item.state == .pending ? .secondary : .primary)
                            if let note = item.note {
                                Text(note)
                                    .font(.caption)
                                    .foregroundStyle(item.state == .failed ? .red : .secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("cloud-connect-item-\(item.id.rawValue)")
                }
            }
            if run.outcome != .running {
                HStack {
                    Spacer()
                    Button("Close") { model.closeConnectRun() }
                        .controlSize(.small)
                        .accessibilityIdentifier("cloud-connect-close")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.25)))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud-connect-checklist")
    }

    @ViewBuilder
    private func checkIcon(_ state: CloudSetupModel.ConnectItem.State) -> some View {
        switch state {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped: Image(systemName: "minus.circle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    /// The policy change, collapsed until asked for: what Connect will add before any token
    /// (against an empty policy until the real one is read), then exactly what it wrote.
    private func policyDiffSection(_ diff: String) -> some View {
        let planned = !model.policyDiffApplied && diff == CloudSetupModel.plannedPolicyDiff
        let title = model.policyDiffApplied ? "Policy change Flight Deck made" : "Policy change Flight Deck will make"
        return DisclosureGroup(isExpanded: $policyDiffExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                if planned {
                    Text("Shown against an empty policy: your rules stay as they are, and these are merged in.")
                        .foregroundStyle(.secondary)
                }
                // Its own height (a policy diff is a few hunks), scrolling only sideways for long lines.
                ScrollView(.horizontal) {
                    DiffText(diff: diff)
                        .padding(.vertical, 6)
                }
                .background(Color.primary.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.1)))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .padding(.top, 4)
        } label: {
            Text(title)
        }
        .font(.caption)
        .accessibilityIdentifier("cloud-tailscale-diff")
    }

    /// A large spinner over what is happening, centred in a tinted panel so a step that is
    /// waiting on the user reads as live rather than stuck.
    private func spinnerPanel<Accessory: View>(title: String, detail: String?,
                                               @ViewBuilder accessory: () -> Accessory) -> some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            accessory()
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, 16)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// A unified diff, one monospaced line each: additions green, removals red, each on a faint
/// band of its colour, and context lines secondary — the way a code review shows it.
struct DiffText: View {
    let diff: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                let (color, band) = Self.style(line)
                Text(line.isEmpty ? " " : String(line))
                    .foregroundStyle(color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .background(band)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
        .fixedSize(horizontal: true, vertical: false)
    }

    private static func style(_ line: Substring) -> (Color, Color) {
        switch line.first {
        case "+": (.green, .green.opacity(0.12))
        case "-": (.red, .red.opacity(0.12))
        case "@": (.blue, .clear)
        default: (.secondary, .clear)
        }
    }
}
