import AVFoundation
import Foundation
import Observation

/// What a person can tune about voice mode, kept in `UserDefaults` under `voice.` keys the
/// way `AnswerDraftStore` keeps its drafts: read and written directly, no wrapper type.
///
/// Stored properties with a `didSet` rather than computed ones, because `@Observable` only
/// tracks stored state; a computed property over `defaults` would never refresh a view.
@Observable
final class VoiceSettings {
    private static let prefix = "voice."
    /// The follow-up window lengths the picker offers, in seconds. 0 turns it off.
    static let followUpChoices = [0, 3, 5, 8]

    @ObservationIgnored private let defaults: UserDefaults

    /// `nil` means the system's default voice.
    var voiceIdentifier: String? { didSet { defaults.set(voiceIdentifier, forKey: Self.prefix + "voiceIdentifier") } }
    var rate: Float { didSet { defaults.set(rate, forKey: Self.prefix + "rate") } }
    var followUpSeconds: Int { didSet { defaults.set(followUpSeconds, forKey: Self.prefix + "followUpSeconds") } }
    var announceFinished: Bool { didSet { defaults.set(announceFinished, forKey: Self.prefix + "announceFinished") } }
    var earcons: Bool { didSet { defaults.set(earcons, forKey: Self.prefix + "earcons") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func has(_ key: String) -> Bool { defaults.object(forKey: Self.prefix + key) != nil }
        voiceIdentifier = defaults.string(forKey: Self.prefix + "voiceIdentifier")
        rate = has("rate") ? defaults.float(forKey: Self.prefix + "rate") : AVSpeechUtteranceDefaultSpeechRate
        followUpSeconds = has("followUpSeconds") ? defaults.integer(forKey: Self.prefix + "followUpSeconds") : 5
        announceFinished = has("announceFinished") ? defaults.bool(forKey: Self.prefix + "announceFinished") : true
        earcons = has("earcons") ? defaults.bool(forKey: Self.prefix + "earcons") : true
    }
}
