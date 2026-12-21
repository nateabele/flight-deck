import AppKit
import IntakeKit
import SwiftUI

/// Settings → Flight Control → Parallel intakes, for one project: one row that says where it stands, and the
/// fields or the exact commands under it once the person opens it.
struct LaneSettingsSection: View {
    let project: String
    @ObservedObject var preferences: PreferencesStore
    @StateObject private var model: LaneSetupModel
    @Environment(\.controlActiveState) private var window

    init(project: String, preferences: PreferencesStore, lastLog: @escaping () -> URL? = { nil }, keepsBranch: @escaping () -> Bool = { false },
         ownWorktrees: OwnWorktreesWatch? = nil) {
        self.init(project: project, preferences: preferences,
                  model: LaneSetupModel(.live(project: project, preferences: preferences, lastLog: lastLog, keepsBranch: keepsBranch,
                                              ownWorktrees: ownWorktrees)))
    }

    /// `model`: one that a render has brought to the state it draws.
    init(project: String, preferences: PreferencesStore, model: @autoclosure @escaping () -> LaneSetupModel) {
        self.project = project
        self.preferences = preferences
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        Section("Parallel intakes in \(URL(fileURLWithPath: project).lastPathComponent)") {
            header
            switch model.step {
            case .closed: if model.hasOlderApproval { withdraw }
            case .looking: looking
            case .editing: LaneSettingsFields(model: model)
            case .reviewing(let settings): LaneCommandReview(model: model, settings: settings)
            }
        }
        .onAppear(perform: openIfAsked)
        .onChange(of: preferences.laneSettingsProject) { openIfAsked() }
        // The file is in the repository: a pull may have changed it while the window was behind another.
        .onChange(of: window) { model.refresh() }
        .task(id: window) { await model.look() }
    }

    private func openIfAsked() {
        guard preferences.laneSettingsProject == project else { return }
        preferences.laneSettingsProject = nil
        model.open()
    }

    private var header: some View {
        let text = LaneSettingsText.header(model.state, step: model.step, isProposal: model.isProposal)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(text.title)
                    .foregroundStyle(text.needsYou ? AnyShapeStyle(providerWarningColor) : AnyShapeStyle(.primary))
                    .accessibilityIdentifier("lanes-state")
                Text(text.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("lanes-detail")
                if model.step == .closed, let note = model.note {
                    LaneCaption(note, needsYou: true).accessibilityIdentifier("lanes-note")
                }
            }
            Spacer(minLength: 12)
            Button(text.button, action: press)
                .fixedSize()
                .accessibilityIdentifier("lanes-open")
        }
    }

    private var withdraw: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            LaneCaption(LaneSettingsText.withdrawing)
            Spacer(minLength: 0)
            Button("Withdraw Approval") { model.withdraw() }
                .fixedSize()
                .accessibilityIdentifier("lanes-withdraw")
        }
    }

    private func press() {
        if model.step != .closed { model.close(); return }
        if case .invalid = model.state {
            NSWorkspace.shared.activateFileViewerSelecting([LaneSettingsStore.fileURL(project: URL(fileURLWithPath: project, isDirectory: true))])
            return
        }
        model.open()
    }

    private var looking: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Looking for the tests and for files that git ignores…").foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("lanes-looking")
    }
}

/// The section's first row.
enum LaneSettingsText {
    static let place = "These settings are kept in .flightdeck/lanes.json in this project."

    /// Top of the approval: the commands are the repository's text, and nothing here limits them.
    static let runsAsYou = "This is exactly what will run on this Mac, with /bin/sh. It runs with your own rights, outside an agent's sandbox, "
        + "and the tests start by themselves after each wave of an intake."

    /// The two settings besides the commands that the approval covers, as they stand in the file: what decides
    /// whether a failing branch lands, and which branch Landing updates.
    static func approvedSettings(_ settings: LaneSettings, defaultMain: String? = nil) -> [(title: String, text: String)] {
        var rows: [(title: String, text: String)] = []
        if let pattern = settings.failurePattern {
            rows.append(("Failure pattern, which tells a branch's failures from those that main has too", pattern))
        }
        if let main = settings.main {
            rows.append(("Branch that new branches start from and Landing updates", main))
        } else {
            // Git's own default can change without a question, so the screen says which one it is today.
            rows.append(("No branch is named: Landing updates the branch that git calls main, which is now", defaultMain ?? "the branch that git names"))
        }
        return rows
    }

    /// Beside Stop Using Branches.
    static let stopping = "New intakes share main again. Intakes that have a branch, or are getting one, go on until their work has landed."

    /// Beside Withdraw Approval.
    static let withdrawing = "You approved the commands before. Without that approval, new intakes go on sharing main when the agents no longer use worktrees."

    struct Header: Equatable {
        var title: String
        var detail: String
        var needsYou = false
        var button: String
    }

    static func header(_ state: LaneSetupModel.State, step: LaneSetupModel.Step, isProposal: Bool) -> Header {
        var header = closed(state)
        guard step != .closed else { return header }
        header.button = "Cancel"
        if isProposal {
            header.title = step == .looking ? "Setting up" : "Proposed from this project"
            header.detail = "Nothing is saved or run until you approve the commands."
        } else if state == .ready, case .reviewing = step {
            header.title = "Changed, and not approved yet"
            header.detail = "The commands that you approved before are used until you approve these."
        } else if state == .stopped {
            header.title = "Use branches again"
            header.detail = "Once you approve the commands, a second intake works on its own branch again."
        } else if state == .ownWorktrees {
            header.title = "Set up anyway"
            header.detail = "Once you approve the commands, a second intake works on its own branch."
        }
        return header
    }

    private static func closed(_ state: LaneSetupModel.State) -> Header {
        switch state {
        case .notSetUp:
            Header(title: "Not set up", detail: "A second intake shares main with the first. Once this is set up, it works on its own branch, and each finished wave lands on main after the project's tests pass.",
                   button: "Set Up…")
        case .needsApproval(let isChanged):
            Header(title: isChanged ? "Changed since you approved it" : "Needs your approval",
                   detail: "The commands do not run until you approve them. A second intake shares main until then.", needsYou: true, button: "Review…")
        case .ready:
            Header(title: "Ready", detail: "A second intake works on its own branch. Each finished wave lands on main after the project's tests pass.", button: "Edit…")
        case .stopped:
            Header(title: "Not used", detail: "New intakes share main. Intakes that have a branch, or are getting one, go on until their work has landed.", button: "Use Again…")
        case .finishingNeedsApproval:
            Header(title: "Changed since you approved it", detail: "Intakes that have a branch wait until you approve the commands. New intakes still share main.",
                   needsYou: true, button: "Review…")
        case .ownWorktrees:
            Header(title: "Not used", detail: "This project's agents already use their own worktrees, so new intakes share main.", button: "Set Up Anyway…")
        case .invalid(let why):
            Header(title: "The settings file cannot be used", detail: "\(why). Flight Deck does not write over it: correct it, or delete it and set up again.",
                   needsYou: true, button: "Show File")
        }
    }
}

// MARK: - The fields

private struct LaneSettingsFields: View {
    @ObservedObject var model: LaneSetupModel
    @State private var showsOthers = false

    var body: some View {
        files
        commands
        pattern
        stack
        TextField("Main branch", text: text(\.main), prompt: Text("Found by git"))
            .accessibilityIdentifier("lanes-main")
        finish
        if model.state == .ready { stop }
    }

    /// What it does stands beside it, and an approval undoes it, so it asks nothing more.
    private var stop: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            LaneCaption(LaneSettingsText.stopping)
            Spacer(minLength: 0)
            Button("Stop Using Branches") { model.stopUsing() }
                .fixedSize()
                .accessibilityIdentifier("lanes-stop")
        }
    }

    /// A command's field: only what is typed is in the command's type, not the field's name.
    private func code(_ name: String, _ text: Binding<String>, prompt: String, axis: Axis = .vertical) -> some View {
        TextField(text: text, prompt: Text(prompt), axis: axis) { Text(name).font(.body) }
            .font(.system(.body, design: .monospaced))
    }

    private func text(_ path: WritableKeyPath<LaneSettings, String?>) -> Binding<String> {
        Binding(get: { model.draft[keyPath: path] ?? "" }, set: { model.draft[keyPath: path] = $0.isEmpty ? nil : $0 })
    }

    @ViewBuilder
    private var files: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Files to copy")
                Spacer()
                if model.isScanning {
                    ProgressView().controlSize(.small)
                } else if model.copiedBytes > 0 {
                    Text(Self.size(model.copiedBytes)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            LaneCaption("Git ignores these, so a new branch does not have them. They can hold passwords: the branch's agents can read the copies, "
                            + "and git ignores them there too. A copy takes no space on the disk until it changes.")
            ForEach(model.chosenFiles, content: file)
            if !model.otherFiles.isEmpty {
                if showsOthers { ForEach(model.otherFiles, content: file) }
                Button(showsOthers ? "Show Fewer" : "Show \(model.otherFiles.count) More") { showsOthers.toggle() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityIdentifier("lanes-files-more")
            } else if model.chosenFiles.isEmpty, !model.isScanning {
                Text("None").foregroundStyle(.secondary)
            }
        }
    }

    private func file(_ file: LaneSetupModel.File) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Toggle(isOn: Binding(get: { model.copies(file) }, set: { model.setCopies(file, $0) })) {
                Text(file.path).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle).help(file.path)
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("lanes-file-\(file.path)")
            Spacer(minLength: 12)
            if let size = file.isMissing ? "not found" : file.bytes.map(Self.size) {
                Text(size).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    @ViewBuilder
    private var commands: some View {
        code("Setup command", text(\.setup), prompt: "None")
            .accessibilityIdentifier("lanes-setup")
        VStack(alignment: .leading, spacing: 6) {
            code("Test command", $model.draft.gate, prompt: "Required")
                .accessibilityIdentifier("lanes-gate")
            LaneCaption("Setup runs once in each new branch, the tests before each landing. Both run with /bin/sh, whatever your login shell is. "
                            + "If a script stops its own helpers with kill 0, make it the whole test command.")
        }
    }

    @ViewBuilder
    private var pattern: some View {
        VStack(alignment: .leading, spacing: 6) {
            code("Failure pattern", text(\.failurePattern), prompt: "None", axis: .horizontal)
                .accessibilityIdentifier("lanes-pattern")
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                LaneCaption(model.trial ?? "A regular expression with the test's name in parentheses. It tells a branch's failures from those that main has too.")
                    .accessibilityIdentifier("lanes-trial")
                Spacer(minLength: 0)
                Button("Try on the Last Log") { model.tryPattern() }
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!model.canTryPattern || !model.hasLog)
                    .help(model.hasLog ? "Show which failures the pattern names" : "The project's tests have not run for a landing yet")
                    .accessibilityIdentifier("lanes-try")
            }
        }
    }

    @ViewBuilder
    private var stack: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Test stack", selection: $model.draft.stack) {
                Text("Shared by all branches").tag(LaneStack.shared)
                Text("One for each branch").tag(LaneStack.perLane)
            }
            .accessibilityIdentifier("lanes-stack")
            LaneCaption("What the tests need running, such as a database."
                            + (model.draft.stack == .shared ? "" : " Your commands start it, and get the branch's number in FLIGHT_DECK_LANE_INDEX for ports of its own."))
        }
        if model.draft.stack == .shared {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Stack name", text: text(\.stackName), prompt: Text("None"))
                    .accessibilityIdentifier("lanes-stack-name")
                LaneCaption("With a name, only one agent or landing uses the stack at a time.")
            }
        }
    }

    private var finish: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            LaneStanding(model: model)
            Spacer(minLength: 0)
            Button(model.finishes == .review ? "Review Commands…" : "Save") { model.finish() }
                .buttonStyle(.borderedProminent)
                .disabled(model.problem != nil || model.isChecking || !model.hasChanges)
                .accessibilityIdentifier("lanes-finish")
        }
    }
}

// MARK: - The approval

/// What the person approves: each command whole and exact, and the button under them, so that a long one has
/// to be scrolled past.
private struct LaneCommandReview: View {
    @ObservedObject var model: LaneSetupModel
    let settings: LaneSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LaneSettingsText.runsAsYou)
            if let setup = settings.setup {
                LaneExactCommand(title: "Setup, once in each new branch", command: setup)
            } else {
                LaneCaption("No setup command")
            }
            LaneExactCommand(title: "Tests, before each landing", command: settings.gate)
            ForEach(LaneSettingsText.approvedSettings(settings, defaultMain: model.defaultMain), id: \.title) { row in
                LaneExactCommand(title: row.title, command: row.text)
            }
            if ([settings.setup ?? "", settings.gate] + LaneSettingsText.approvedSettings(settings, defaultMain: model.defaultMain).map(\.text))
                .contains(where: { VisibleCommand.pieces(of: $0).contains(where: \.isNamed) }) {
                LaneCaption("What is orange names a character that does not show, or that can pass for another.")
            }
            // No line limit: each file that is copied is named.
            Text(LaneExactCommand.styled(LaneSetupModel.copies(settings)))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("lanes-copies")
        }
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            LaneStanding(model: model)
            Spacer(minLength: 0)
            Button("Edit") { model.edit() }
                .fixedSize()
                .accessibilityIdentifier("lanes-edit")
            Button("Approve These Commands") { model.approve() }
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .disabled(!model.canApprove)
                .accessibilityIdentifier("lanes-approve")
        }
    }
}

struct LaneExactCommand: View {
    let title: String
    let command: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            // Never a line limit: the whole command, however long.
            Text(Self.styled(command))
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
                .accessibilityIdentifier("lanes-exact")
        }
    }

    static func styled(_ command: String) -> AttributedString {
        VisibleCommand.pieces(of: command).reduce(into: AttributedString()) { whole, piece in
            var part = AttributedString(piece.text)
            if piece.isNamed { part.foregroundColor = providerWarningColor }
            whole += part
        }
    }
}

/// Beside the button that ends the fields or the review: what is wrong, else where the settings go.
private struct LaneStanding: View {
    @ObservedObject var model: LaneSetupModel

    var body: some View {
        if let text = model.note ?? (model.isChecking ? nil : model.problem) {
            LaneCaption(text, needsYou: true).accessibilityIdentifier("lanes-problem")
        } else {
            LaneCaption(LaneSettingsText.place).accessibilityIdentifier("lanes-place")
        }
    }
}

private struct LaneCaption: View {
    let text: String
    var needsYou = false

    init(_ text: String, needsYou: Bool = false) { self.text = text; self.needsYou = needsYou }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(needsYou ? AnyShapeStyle(providerWarningColor) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
            // A grouped form pushes wrapped text to the trailing edge otherwise.
            .multilineTextAlignment(.leading)
    }
}
