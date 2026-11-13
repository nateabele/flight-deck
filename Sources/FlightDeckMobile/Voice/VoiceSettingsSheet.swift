import AVFoundation
import SwiftUI

/// Voice mode's settings (spec §6.4): the voice, its rate, the follow-up window, "finished"
/// announcements and earcons. Each control writes `VoiceSettings` directly; the speaker reads
/// them live, so a change takes effect on the next line spoken.
struct VoiceSettingsSheet: View {
    @Bindable var settings: VoiceSettings
    @Environment(\.dismiss) private var dismiss

    /// The rate slider's ends. AVFoundation's full range runs from a crawl to a gabble; this is
    /// the part of it a person would choose, with the default (0.5) in the middle.
    static let rateRange: ClosedRange<Float> = 0.35...0.65

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Voice", selection: $settings.voiceIdentifier) {
                        Text("System default").tag(String?.none)
                        ForEach(Self.voices(), id: \.identifier) { voice in
                            Text(Self.name(voice)).tag(String?.some(voice.identifier))
                        }
                    }
                    // A pushed list: a menu of twenty voices runs off the screen.
                    .pickerStyle(.navigationLink)
                    VStack(alignment: .leading) {
                        Text("Speaking rate")
                        Slider(value: $settings.rate, in: Self.rateRange) {
                            Text("Speaking rate")
                        } minimumValueLabel: {
                            Image(systemName: "tortoise").accessibilityLabel("Slower")
                        } maximumValueLabel: {
                            Image(systemName: "hare").accessibilityLabel("Faster")
                        }
                    }
                } footer: {
                    Text("Premium and Enhanced voices sound most natural. Download more in Settings › Accessibility › Spoken Content › Voices.")
                }

                Section {
                    Picker("Follow-up window", selection: $settings.followUpSeconds) {
                        ForEach(VoiceSettings.followUpChoices, id: \.self) { seconds in
                            Text(seconds == 0 ? "Off" : "\(seconds) s").tag(seconds)
                        }
                    }
                } footer: {
                    Text("After a reply or a question is read, the mic stays open this long for your answer.")
                }

                Section {
                    Toggle("Announce finished sessions", isOn: $settings.announceFinished)
                    Toggle("Sounds", isOn: $settings.earcons)
                } footer: {
                    Text("Sessions that need you, and agents that stop on an error, are always announced.")
                }
            }
            .navigationTitle("Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// The installed voices for the phone's language, Premium first, then Enhanced, then the
    /// rest, each group by name. Voices are filtered by language, not listed whole: the full
    /// list is every language's novelty voices too, and none of them can read English text.
    static func voices() -> [AVSpeechSynthesisVoice] {
        let language = String(AVSpeechSynthesisVoice.currentLanguageCode().prefix(2))
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(language) }
            .sorted { a, b in
                let (ra, rb) = (rank(a.quality), rank(b.quality))
                return ra != rb ? ra < rb : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
    }

    private static func rank(_ quality: AVSpeechSynthesisVoiceQuality) -> Int {
        switch quality {
        case .premium: 0
        case .enhanced: 1
        default: 2
        }
    }

    private static func name(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: "\(voice.name) (Premium)"
        case .enhanced: "\(voice.name) (Enhanced)"
        default: voice.name
        }
    }
}
