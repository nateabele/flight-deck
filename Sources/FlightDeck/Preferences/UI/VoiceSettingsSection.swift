import IntakeKit
import SwiftUI

/// Settings → Devices → Voice: which models answer the control tower. Each change is stored at
/// once and read by the next request (`TowerSettings.modelFactory`).
struct VoiceSettingsSection: View {
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var models: IntakeService

    @State private var testing = false
    @State private var testResult: String?

    var body: some View {
        Section("Voice") {
            choiceRows(title: "Tower model", choice: primaryBinding, allowsNone: false)
            choiceRows(title: "Backup model", choice: secondaryBinding, allowsNone: true)
            HStack {
                Button(testing ? "Testing…" : "Test") { test() }
                    .disabled(testing)
                    .accessibilityIdentifier("voice-test")
                if let testResult { Text(testResult).font(.caption).foregroundStyle(.secondary) }
            }
            Text("The tower answers spoken requests from a paired phone. The backup model takes over when the first one errors or has not answered after 6 seconds. A change applies to the next request. Test sends one small request to the tower model and uses the model for real.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var primaryBinding: Binding<TowerSettings.Choice?> {
        Binding(get: { preferences.tower.primary },
                set: { if let new = $0 { preferences.updateTower { $0.primary = new } } })
    }
    private var secondaryBinding: Binding<TowerSettings.Choice?> {
        Binding(get: { preferences.tower.secondary }, set: { new in preferences.updateTower { $0.secondary = new } })
    }

    @ViewBuilder
    private func choiceRows(title: String, choice: Binding<TowerSettings.Choice?>, allowsNone: Bool) -> some View {
        let current = choice.wrappedValue
        let slug = title.lowercased().replacingOccurrences(of: " ", with: "-")
        Picker(title, selection: Binding(
            get: { current?.provider.rawValue ?? "none" },
            set: { raw in
                guard let provider = TowerSettings.Provider(rawValue: raw) else { choice.wrappedValue = nil; return }
                choice.wrappedValue = provider == .claude
                    ? .init(provider: .claude, model: "claude-haiku-5-5", effort: nil, localURL: nil)
                    : .init(provider: .local, model: "", effort: nil, localURL: "http://127.0.0.1:11434/v1")
            })) {
            if allowsNone { Text("None").tag("none") }
            Text("Claude").tag(TowerSettings.Provider.claude.rawValue)
            Text("A model on this Mac").tag(TowerSettings.Provider.local.rawValue)
        }
        .accessibilityIdentifier("voice-\(slug)-provider")

        if let current {
            switch current.provider {
            case .claude:
                let options = models.detectedModels.map { $0.menuOptions(for: .claude) }
                    ?? AvailableModels(codex: nil, claude: nil).menuOptions(for: .claude)
                // A stored id the list no longer holds stays selectable, so opening Settings
                // never silently rewrites it.
                let listed = options.contains { $0.id == current.model } ? options : options + [ModelOption(id: current.model, name: current.model)]
                Picker("Model", selection: field(choice, \.model)) {
                    ForEach(listed, id: \.id) { Text($0.name).tag($0.id) }
                }
                .accessibilityIdentifier("voice-\(slug)-model")
                let efforts = models.detectedModels.map { $0.effortValues(agent: .claude, model: current.model) }
                    ?? AvailableModels(codex: nil, claude: nil).effortValues(agent: .claude, model: current.model)
                if !efforts.isEmpty {
                    Picker("Effort", selection: Binding(
                        get: { current.effort ?? "" },
                        set: { new in var c = current; c.effort = new.isEmpty ? nil : new; choice.wrappedValue = c })) {
                        Text("Default").tag("")
                        ForEach(efforts, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    .accessibilityIdentifier("voice-\(slug)-effort")
                }
            case .local:
                TextField("Local server address", text: Binding(
                    get: { current.localURL ?? "" },
                    set: { new in var c = current; c.localURL = new; choice.wrappedValue = c }))
                    .accessibilityIdentifier("voice-\(slug)-address")
                TextField("Model name", text: field(choice, \.model))
                    .accessibilityIdentifier("voice-\(slug)-model")
                if (try? AgentLocalUpstream.parse(current.localURL ?? "")) == nil {
                    Text("Use an address on this Mac, such as http://127.0.0.1:11434/v1.")
                        .font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    private func field(_ choice: Binding<TowerSettings.Choice?>, _ key: WritableKeyPath<TowerSettings.Choice, String>) -> Binding<String> {
        Binding(get: { choice.wrappedValue?[keyPath: key] ?? "" },
                set: { new in if var c = choice.wrappedValue { c[keyPath: key] = new; choice.wrappedValue = c } })
    }

    /// One tiny request straight to the main model (no fleet actions, no tower service).
    private func test() {
        let settings = preferences.tower
        let available = models.detectedModels
        testing = true; testResult = nil
        Task {
            let started = ContinuousClock.now
            let text: String
            do {
                let model = try settings.primary.build(runner: SystemHeadlessRunner(), available: available)
                _ = try await model.complete(system: "Reply with the JSON object {\"ok\": true} and nothing else.",
                                             user: "ping",
                                             schema: #"{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}"#)
                let d = started.duration(to: .now).components
                text = String(format: "Answered in %.1f s", Double(d.seconds) + Double(d.attoseconds) / 1e18)
            } catch TowerModelError.failed(let why) {
                text = "Failed: \(why)"
            } catch {
                text = "Failed: \(error is TowerModelError ? "no answer" : "address not allowed")"
            }
            testing = false; testResult = text
        }
    }
}
