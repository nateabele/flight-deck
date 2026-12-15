import SwiftUI
import IntakeKit

/// Replaces the old single-agent Claude tab. The list on the left is both the agent
/// registry and the shortcut binding — row 1 is ⌘N, row 2 ⌘⇧N, row 3 ⌘⇧⌥N — so the shortcut
/// is shown inline on each row rather than hidden in a help string. Dragging a row is what
/// rebinds ⌘N: see `Preferences.moveAgents` and `NewSessionAffordance`.
struct AgentsSettingsTab: View {
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var sessions: SessionStore
    /// Where grok's and gemini's model lists come from; nil uses the store's own planning
    /// service. A seam for the offscreen renders, which must not build a real one.
    var modelSource: IntakeService?
    @State private var selection: AgentID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // No General tab exists, so the global guided-mode answer lives at the top of this one.
            GuidedModeSection(preferences: preferences)
            Divider()
            panes
            // Stream H: the GPL source offer for the agent VM's kernel, which Flight Deck
            // downloads on first use and never bundles.
            HStack(spacing: 4) {
                Text("Planning agents run in a Linux VM on macOS 26 and later. Its Linux kernel \(AgentVMPins.kernelVersion) is GPL-2.0:")
                Link("source", destination: AgentVMPins.kernelSource)
                    .accessibilityIdentifier("settings-kernel-source")
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private var panes: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(preferences.preferences.agents, id: \.id) { settings in
                    HStack {
                        Text(settings.id.displayName)
                        Spacer()
                        Text(shortcut(for: settings.id))
                            .foregroundStyle(.secondary)
                            .monospaced()
                    }
                    .tag(settings.id)
                }
                .onMove { offsets, destination in
                    preferences.preferences.moveAgents(fromOffsets: offsets, toOffset: destination)
                }
            }
            // `idealWidth` is what HSplitView opens at; `minWidth` alone let the list claim
            // whatever width its longest row wanted, which was most of the window.
            .frame(minWidth: 140, idealWidth: 160, maxWidth: 280)

            Group {
                let agent = selection ?? preferences.preferences.agents.first?.id ?? .claude
                // Accounts used to lead each pane; they are one list in Settings → Accounts now
                // (unify brief R7), so this pane is the agent's options alone.
                switch AgentOptionsPane(agent: agent) {
                case .codex:       CodexOptionsForm(preferences: preferences)
                case .claudeFlags: ClaudeOptionsPane(preferences: preferences)
                case .opencode:    OpenCodeOptionsForm(preferences: preferences)
                case .model(let agent):
                    DetectedModelsReader(service: modelSource ?? sessions.intakeService) { available in
                        TabModelOptionsForm(agent: agent, options: globalOptions(agent), available: available)
                    }
                }
            }
            .frame(minWidth: 380)
        }
    }

    /// The agent's global row, looked up by id like `CodexOptionsForm.options` — the list's
    /// order is the shortcut binding, not a storage index.
    private func globalOptions(_ agent: AgentID) -> Binding<AgentOptions> {
        Binding(
            get: { preferences.preferences.agents.first { $0.id == agent }?.options ?? .empty(for: agent) },
            set: { newValue in
                guard let index = preferences.preferences.agents.firstIndex(where: { $0.id == agent }) else { return }
                preferences.preferences.agents[index].options = newValue
            }
        )
    }

    private func shortcut(for agent: AgentID) -> String {
        NewSessionAffordance.slots(for: preferences.preferences.agents)
            .first { $0.agent == agent }?.shortcutDisplay ?? ""
    }
}

/// "Guided mode": the global answer to "Do you write code?". A project can override it from
/// Settings → Projects.
struct GuidedModeSection: View {
    @ObservedObject var preferences: PreferencesStore

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("Guided mode").font(.headline)
            Picker("Do you write code?", selection: Binding(
                get: { preferences.guideMode },
                set: { preferences.guideMode = $0 }
            )) {
                Text("Yes").tag(GuideMode.developer)
                Text("A little").tag(GuideMode.guidedExplain)
                Text("No").tag(GuideMode.guided)
            }
            .fixedSize()
            .accessibilityIdentifier("prefs-guide-mode")
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

/// Global defaults: the flags every new session starts with, in every project.
///
/// Formerly `ClaudeSettingsTab`, the app's only Preferences tab before agent adapters — this
/// is that same body, moved under the Agents list's claude row. Bound to the claude row's
/// `AgentOptions` in `preferences.agents`, not `globalFlags`: `SessionStore.options(for:project:)`
/// resolves a launch's flags via `PreferencesStore.resolvedOptions(for:project:)`, which reads
/// that row, and `globalFlags` survives only as a decode-only legacy field.
struct ClaudeOptionsPane: View {
    @ObservedObject var preferences: PreferencesStore
    /// Emitted above this pane's own "Startup" section, inside the same `Form`. Nothing passes
    /// it since accounts moved to their own tab; kept as the seam `FlagEditor.header` mirrors.
    var leading: (() -> AnyView)?

    /// Reads and writes the claude row's flags within `preferences.agents`, wherever that row
    /// currently sits — the list's order is the shortcut binding, not a storage index, so this
    /// looks the row up by id rather than assuming a position. Mirrors `CodexOptionsForm.options`.
    private var flags: Binding<FlagSet> {
        Binding(
            get: {
                guard case .claude(let flags)? = preferences.preferences.agents
                    .first(where: { $0.id == .claude })?.options
                else { return FlagSet() }
                return flags
            },
            set: { newValue in
                guard let index = preferences.preferences.agents.firstIndex(where: { $0.id == .claude })
                else { return }
                preferences.preferences.agents[index].options = .claude(newValue)
            }
        )
    }

    var body: some View {
        FlagEditor(
            flags: flags,
            inherited: nil,
            lockedPrefix: Self.placeholderPrefix,
            header: {
                AnyView(
                    Group {
                        if let leading { leading() }
                        AgentStartupSection(preferences: preferences)
                    }
                )
            }
        )
    }

    /// There is no real session in the global tab, so the immutable prefix shows what
    /// Flight Deck will substitute rather than a concrete id and name. Deliberately not
    /// generated by calling `ClaudeSession.lockedPrefix` with sentinel values — that would
    /// route the placeholder text through `sanitizedName`/`shellQuoted` and render as
    /// `--name '⟨session title⟩'`, which is worse. Nothing else keeps this in step with
    /// `lockedPrefix`'s actual flag sequence, so
    /// `ClaudeSessionTests.testPlaceholderPrefixMatchesTheRealPrefixShape` pins the shape.
    static let placeholderPrefix = "claude --session-id ⟨generated⟩ --name ⟨session title⟩"
}

/// This is an app-wide preference; every agent pane must edit the same value.
struct AgentStartupSection: View {
    @ObservedObject var preferences: PreferencesStore

    var body: some View {
        Section("Startup") {
            Toggle(
                "Auto-resume running sessions on restart",
                isOn: Binding(
                    get: { preferences.autoResumesRunningSessions },
                    set: { preferences.autoResumesRunningSessions = $0 }
                )
            )
            .accessibilityIdentifier("prefs-auto-resume")
            // States the busy/shell rule in the user's terms: "running" is not
            // self-evident from the label, and the exclusions are the surprising
            // half.
            Text("Sessions that were working when Flight Deck last quit are asked to continue once they have resumed. Sessions that were idle, or waiting on you, are left alone.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
