import FleetKit
import SwiftUI

#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// The architecture view's colours (plan architecture view, spec §3). Added and removed are the
/// system green and red with brightness and saturation each multiplied by 0.9 (`ArchTone`), taken
/// in HSB from the colour the system resolves for the current appearance, so the adjustment holds
/// in light and in dark mode. Modified is the system orange, moved the system purple. These are the
/// view's own: `TaskChangeTone` and every other view keep theirs.
///
/// Compiled into both apps (`Sources/ArchView`), so the one place the Mac's `NSColor` and the
/// phone's `UIColor` differ is here.
enum ArchPalette {
    enum System { case green, red }

    /// The system colour for `system` resolved under the whole appearance (light or dark, and
    /// Increase Contrast's variants), as HSB, softened.
    #if canImport(AppKit)
    static func softened(_ system: System, appearance: NSAppearance) -> ArchTone.HSBA {
        let base: NSColor = system == .green ? .systemGreen : .systemRed
        var out = ArchTone.HSBA(hue: 0, saturation: 0, brightness: 0, alpha: 1)
        appearance.performAsCurrentDrawingAppearance {
            let c = base.usingColorSpace(.sRGB) ?? base
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            out = ArchTone.softened(hue: Double(h), saturation: Double(s), brightness: Double(b), alpha: Double(a))
        }
        return out
    }

    static func softened(_ system: System, dark: Bool) -> ArchTone.HSBA {
        softened(system, appearance: NSAppearance(named: dark ? .darkAqua : .aqua) ?? .currentDrawing())
    }

    private static func dynamic(_ system: System) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let t = softened(system, appearance: appearance)
            return NSColor(hue: t.hue, saturation: t.saturation, brightness: t.brightness, alpha: t.alpha)
        })
    }
    #else
    static func softened(_ system: System, traits: UITraitCollection) -> ArchTone.HSBA {
        let base: UIColor = system == .green ? .systemGreen : .systemRed
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        base.resolvedColor(with: traits).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return ArchTone.softened(hue: Double(h), saturation: Double(s), brightness: Double(b), alpha: Double(a))
    }

    static func softened(_ system: System, dark: Bool) -> ArchTone.HSBA {
        softened(system, traits: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
    }

    private static func dynamic(_ system: System) -> Color {
        Color(uiColor: UIColor { traits in
            let t = softened(system, traits: traits)
            return UIColor(hue: t.hue, saturation: t.saturation, brightness: t.brightness, alpha: t.alpha)
        })
    }
    #endif

    static let added = dynamic(.green)
    static let removed = dynamic(.red)
    static let modified = Color.orange
    static let moved = Color.purple
    static let accent = Color.accentColor

    /// The colour of a mark's badge, tally and chip; context is grey.
    static func color(_ mark: ArchOutline.Mark) -> Color {
        switch mark {
        case .added: added
        case .removed: removed
        case .modified: modified
        case .moved: moved
        case .context: Color.secondary
        }
    }

    /// The same colour at the low alpha of a badge or an active chip.
    static func wash(_ mark: ArchOutline.Mark) -> Color { color(mark).opacity(mark == .context ? 0 : 0.15) }
}
