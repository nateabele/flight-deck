import Foundation

/// The architecture view's tone-down of the system green and red (plan architecture view, spec §3):
/// brightness and saturation each multiplied by 0.9, in HSB ("Tone down the brightness and
/// saturation of the green and red by 10%"). Pure arithmetic, so both apps share one rule; each
/// applies it to the system colour resolved for the current appearance (`ArchPalette`).
public enum ArchTone {
    public static let factor = 0.9

    public struct HSBA: Equatable, Sendable {
        public var hue: Double, saturation: Double, brightness: Double, alpha: Double
        public init(hue: Double, saturation: Double, brightness: Double, alpha: Double) {
            self.hue = hue; self.saturation = saturation; self.brightness = brightness; self.alpha = alpha
        }
    }

    public static func softened(hue: Double, saturation: Double, brightness: Double, alpha: Double) -> HSBA {
        HSBA(hue: hue, saturation: saturation * factor, brightness: brightness * factor, alpha: alpha)
    }
}
