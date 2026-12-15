import FleetKit
import OSLog
import SwiftUI

/// Where the user arms pairing, sees who is attached, and revokes.
///
/// The list and the attached indicator are not polish: §11 of the fleet spec is explicit
/// that a paired phone is fully privileged, and these two controls are the only place the
/// user can see or undo that.
///
/// Shaped like the rest of this window: a grouped `Form`, a section header, the list carrying
/// its own rows, and a caption beneath explaining what the list means. What it used to be was
/// a bare push button floating above a bare `List`, with the empty-state sentence centred in
/// the middle of an otherwise blank pane, which is a shape no other tab here uses.
///
/// Revoking is a per-row button and NOT a `−` under the list operating on `List` selection,
/// which is what it was for one revision and which shipped inert. The `−` was enabled, its
/// action ran, and `selectedDevice` was `nil` — the row highlighted, but `List(selection:)`
/// never delivered that to the binding, so the button assigned `nil` to `pendingRevocation`
/// and a dialog keyed on it being non-`nil` correctly presented nothing. Nothing about the
/// presentation was wrong; it was never asked to present.
///
/// The lesson taken is not "wire the selection up more carefully". It is that the most
/// security-relevant control in the app should not depend on a binding that can fail silently
/// while still looking right. A row's own button closes over its own `device`, so it cannot be
/// nil, and the failure mode is structurally unavailable rather than merely fixed. That is
/// also the shape `ShellSettingsTab` and `CodexOptionsForm` already use for removing a row
/// from a `Form` — a borderless `minus.circle` on the row — so it is the house pattern too.
struct DevicesSettingsTab: View {
    private static let logger = Logger(
        subsystem: "dev.flightdeck.FlightDeck", category: "fleet"
    )

    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var service: FleetService

    /// Both the sheet's presentation and its content. See the `.sheet(item:)` below.
    @State private var pairingWindow: ArmedPairing?
    @State private var armError: String?
    @State private var pendingRevocation: PairedDevice?
    @State private var editingSlot: UUID?
    @State private var editingName = ""

    /// Read at launch, like `FlightDeckAnswerTrigger`: a socket that appeared and vanished
    /// under a running app would be a second lifetime to reason about, so the toggle only
    /// takes effect at relaunch even though `@AppStorage` could push it live.
    @AppStorage(ControlEnvironment.enabledKey) private var controlSocketEnabled = true
    /// Unlike the toggle above, this takes effect immediately: `FleetService.scopeLevel()`
    /// calls `ControlScope.level()` fresh on every command, so there is no running listener
    /// state for a changed preference to get out of sync with.
    @AppStorage(ControlScope.defaultsKey) private var scopeRaw = ControlScopeLevel.full.rawValue
    @AppStorage(ControlScope.flightControlDefaultsKey)
    private var flightControlRaw = FlightControlScopeLevel.followsLevel.rawValue
    /// The notice's "Don't let agents suggest reports" turns this off; read by `BugReportDesk` on every request.
    @AppStorage(BugReportPreference.agentDraftsKey) private var agentBugReports = true

    /// Provisional slots are an open pairing window, not a paired device — they belong on
    /// the sheet's countdown, not in a list the user reads as "who can reach this Mac".
    private var devices: [PairedDevice] {
        preferences.pairedDevices.filter { !$0.isProvisional }
    }

    var body: some View {
        Form {
            Section("Paired Devices") {
                VStack(alignment: .leading, spacing: 4) {
                    List {
                        if devices.isEmpty {
                            // In the list rather than centred in the pane: the box is the
                            // thing that is empty, and this is the sentence that says so.
                            Text("No devices paired. Flight Deck is not reachable from any other device.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("devices-empty")
                        } else {
                            ForEach(devices) { device in
                                row(for: device)
                            }
                        }
                    }
                    .frame(height: listHeight)
                    .accessibilityIdentifier("devices-list")

                    HStack(spacing: 4) {
                        Button {
                            arm()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .help("Pair a Device…")
                        .accessibilityIdentifier("devices-pair-button")

                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 2)

                    if let armError {
                        Text(armError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("devices-arm-error")
                    }

                    Text("A paired device can see every session on this Mac and act on it. Double-click a name to rename it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Blocked Prompts") {
                // Off by default — see `PreferencesStore.allowsBlockedPromptAbort`. This is the
                // only place the switch is surfaced. It gates `FleetCommand.abortPrompt` at
                // `FleetService`'s own handler, before the store is touched at all, and it is
                // also carried to phones as `WireSession.allowsBlockedAbort` so the Blocked
                // card's button is not drawn on a Mac that would only refuse it.
                Toggle(
                    "Allow phones to dismiss unreadable dialogs",
                    isOn: Binding(
                        get: { preferences.allowsBlockedPromptAbort },
                        set: { preferences.allowsBlockedPromptAbort = $0 }
                    )
                )
                .accessibilityIdentifier("prefs-allows-blocked-prompt-abort")

                Text("When Flight Deck cannot tell what a session is waiting on, a paired phone may send Escape without knowing which prompt it is answering.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Canvas") {
                Toggle("Enable Flight Deck Canvas", isOn: Binding(
                    get: { service.canvas?.isEnabled ?? false },
                    set: { service.canvas?.setEnabled($0); service.objectWillChange.send() }))
                    .accessibilityIdentifier("prefs-canvas-enabled")
                Text("Enable the managed flightdeck-canvas skill for visual previews. Turning Canvas off removes unchanged managed files, blocks changes, and retains readable history.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let message = service.canvas?.skillDeliveryStatus?(), !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }

            Section("Command Line") {
                // Read at launch, like `FlightDeckAnswerTrigger`: a socket that appeared and
                // vanished under a running app would be a second lifetime to reason about.
                Toggle("Enable the flightdeck control socket (takes effect at relaunch)",
                       isOn: $controlSocketEnabled)
                Picker("Agents in tabs may control", selection: $scopeRaw) {
                    Text("Any tab").tag(ControlScopeLevel.full.rawValue)
                    Text("Only their own tab").tag(ControlScopeLevel.ownSession.rawValue)
                    Text("Nothing (read only)").tag(ControlScopeLevel.readOnly.rawValue)
                }
                Picker("Agents in tabs may manage Flight Control", selection: $flightControlRaw) {
                    Text("As above").tag(FlightControlScopeLevel.followsLevel.rawValue)
                    Text("Only their own project").tag(FlightControlScopeLevel.ownProject.rawValue)
                    Text("Nothing (read only)").tag(FlightControlScopeLevel.readOnly.rawValue)
                }
                .accessibilityIdentifier("prefs-flight-control-scope")
                Text("Managing means creating, releasing, sending back and steering intakes and swarms. “As above” follows the setting above, which refuses all of it unless an agent may control any tab. “Only their own project” lets an agent manage the project its tab belongs to and no other. Agents can always read intakes and tasks.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Let agents suggest reports about Flight Deck", isOn: $agentBugReports)
                    .accessibilityIdentifier("prefs-agent-bug-reports")
                Text("When something goes wrong in Flight Deck, an agent may write a draft, and the sidebar asks whether you want to send it. Turn this off and agents write none. On or off, a report is never sent unless you read it and press Send. Help → Report a Problem… always works.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("A guardrail, not a sandbox: it stops a well-behaved agent reaching past its own tab by mistake. Any program running as you can bypass it. Your own shell is never restricted.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // `.sheet(item:)`, not `.sheet(isPresented:)` with a companion optional. The latter
        // presents on the boolean and renders whatever the optional happens to be at that
        // moment — which was `nil`, so the sheet opened as an empty 200pt box with no content
        // and no way out. Keying on the value makes "there is a window" and "the sheet is up"
        // the same fact rather than two that can disagree.
        .sheet(item: $pairingWindow) { window in
            PairingCodeSheet(service: service, preferences: preferences, window: window)
        }
        // Title, then message — the shape every other confirmation in this window uses. The
        // whole consequence used to be crammed into the title, where macOS renders it as a
        // wall of bold text with no question in it.
        .confirmationDialog(
            "Revoke “\(pendingRevocation?.name ?? "")”?",
            isPresented: Binding(
                get: { pendingRevocation != nil },
                set: { if !$0 { pendingRevocation = nil } }
            ),
            presenting: pendingRevocation
        ) { device in
            Button("Revoke", role: .destructive) { revoke(device) }
            Button("Cancel", role: .cancel) { pendingRevocation = nil }
        } message: { device in
            Text("\(device.name) will stop receiving your sessions immediately and will have to be paired again.")
        }
    }

    /// Sized to its contents, capped, exactly as `AccountsSection` sizes its own listbox: one
    /// paired phone is the common case and a fixed box left most of it empty, while a fleet of
    /// them scrolls rather than pushing the caption out of the section.
    private static let rowHeight: CGFloat = 24

    private var listHeight: CGFloat {
        // Two rows' worth when empty — the empty-state sentence wraps, and a one-row box
        // would truncate the half of it that names the consequence.
        let rows = devices.isEmpty ? 2 : min(devices.count, 6)
        return CGFloat(rows) * Self.rowHeight + 8
    }

    /// Double-click to rename, the way an account renames — and it can be that now, because
    /// nothing on this row competes with a click any more. While revoking read `List`
    /// selection, this gesture and the selection it needed were after the same click.
    ///
    /// The revoke button closes over `device`. That is the whole point of it being here: there
    /// is no intermediate binding to be out of date, empty, or quietly not wired, so the
    /// button either runs with this row's device or does not run at all. `minus.circle` rather
    /// than a red `Revoke`, matching `ShellSettingsTab` and `CodexOptionsForm`, so the pane
    /// still reads as a list of who can reach this Mac rather than a column of delete buttons.
    @ViewBuilder
    private func row(for device: PairedDevice) -> some View {
        HStack(spacing: 6) {
            if editingSlot == device.slot {
                TextField("Name", text: $editingName, onCommit: { commitRename(device) })
                    .textFieldStyle(.plain)
                    .onExitCommand { editingSlot = nil }
            } else {
                Text(device.name)
                    .onTapGesture(count: 2) { beginRename(device) }
            }

            Spacer()

            if service.attachedSlots.contains(device.slot) {
                Text("Connected")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Text(lastSeenText(for: device))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                pendingRevocation = device
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Revoke \(device.name)")
            .accessibilityIdentifier("device-revoke-\(device.slot.uuidString)")
        }
    }

    private func lastSeenText(for device: PairedDevice) -> String {
        guard let lastSeenAt = device.lastSeenAt else { return "Never connected" }
        return lastSeenAt.formatted(.relative(presentation: .named))
    }

    private func beginRename(_ device: PairedDevice) {
        editingSlot = device.slot
        editingName = device.name
    }

    private func commitRename(_ device: PairedDevice) {
        let trimmed = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            preferences.renameDevice(slot: device.slot, to: trimmed)
        }
        editingSlot = nil
    }

    private func arm() {
        armError = nil
        Task {
            do {
                pairingWindow = try await service.arm()
            } catch {
                // `arm()` refuses rather than handing out a code with `host:0` endpoints —
                // see `FleetService.arm`. Say so instead of the sheet silently not opening.
                armError = "Flight Deck could not open a listener, so this Mac cannot be paired right now."
            }
        }
    }

    private func revoke(_ device: PairedDevice) {
        preferences.revokeDevice(slot: device.slot)
        pendingRevocation = nil
        if editingSlot == device.slot { editingSlot = nil }
        armError = nil
        Task {
            do {
                try await service.reloadKeys()
            } catch {
                // The device is already gone from `preferences.pairedDevices`, so the list is
                // correct — but a listener that failed to restart is still running with its
                // old key set, which means it may keep accepting this device until relaunch.
                // Silently swallowing that (the old `try?`) let the UI claim revocation was
                // total when it might not have been.
                Self.logger.error(
                    "revoke failed to reload the listener's key set: \(error.localizedDescription, privacy: .public)"
                )
                armError =
                    "\(device.name) was removed from the list, but Flight Deck could not restart its listener — this Mac may still accept it until Flight Deck restarts."
            }
        }
    }
}
