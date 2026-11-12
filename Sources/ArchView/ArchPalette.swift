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

    /// `base` for `system` resolved in light or dark, as HSB, and softened.
    static func softened(_ system: System, dark: Bool) -> ArchTone.HSBA {
        var h = 0.0, s = 0.0, b = 0.0, a = 0.0
        #if canImport(AppKit)
        let base: NSColor = system == .green ? .systemGreen : .systemRed
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) ?? .currentDrawing()
        appearance.performAsCurrentDrawingAppearance {
            let c = base.usingColorSpace(.sRGB) ?? base
            var hh: CGFloat = 0, ss: CGFloat = 0, bb: CGFloat = 0, aa: CGFloat = 0
            c.getHue(&hh, saturation: &ss, brightness: &bb, alpha: &aa)
            (h, s, b, a) = (Double(hh), Double(ss), Double(bb), Double(aa))
        }
        #else
        let base: UIColor = system == .green ? .systemGreen : .systemRed
        let resolved = base.resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        var hh: CGFloat = 0, ss: CGFloat = 0, bb: CGFloat = 0, aa: CGFloat = 0
        resolved.getHue(&hh, saturation: &ss, brightness: &bb, alpha: &aa)
        (h, s, b, a) = (Double(hh), Double(ss), Double(bb), Double(aa))
        #endif
        return ArchTone.softened(hue: h, saturation: s, brightness: b, alpha: a)
    }

    private static func dynamic(_ system: System) -> Color {
        #if canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let t = softened(system, dark: dark)
            return NSColor(hue: t.hue, saturation: t.saturation, brightness: t.brightness, alpha: t.alpha)
        })
        #else
        Color(uiColor: UIColor { traits in
            let t = softened(system, dark: traits.userInterfaceStyle == .dark)
            return UIColor(hue: t.hue, saturation: t.saturation, brightness: t.brightness, alpha: t.alpha)
        })
        #endif
    }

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
