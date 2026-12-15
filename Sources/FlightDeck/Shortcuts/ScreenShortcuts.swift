import AppKit
import SwiftUI

/// The shortcuts of the controls on screen, for the ⌘/ overlay's "On Screen" group.
///
/// **Why a registry.** These chords sit on buttons and focused views, not menu items, on purpose:
/// a menu item's key equivalent is offered ahead of Ghostty's bindings (`MenuKeyEquivalents`), so
/// ⌘⌫ in the menu would stop deleting to line start in every terminal. The menu walk in
/// `ShortcutCatalog` therefore cannot see them, and AppKit exposes no key equivalent on a SwiftUI
/// button to search for. So the control says what it answers to, through the same table the
/// planning menus read (`PaneMenuRegistry`): one dictionary write, nothing published.
enum ScreenShortcuts {
    static let registry = PaneMenuRegistry<[ShortcutItem]>()

    /// What is visible in `window` right now, in the order the controls appeared.
    @MainActor static func items(in window: NSWindow?) -> [ShortcutItem] {
        registry.visibleValues(in: window).flatMap { $0 }
    }
}

extension ShortcutItem {
    init(_ title: String, _ shortcut: KeyboardShortcut) {
        var flags: NSEvent.ModifierFlags = []
        if shortcut.modifiers.contains(.control) { flags.insert(.control) }
        if shortcut.modifiers.contains(.option) { flags.insert(.option) }
        if shortcut.modifiers.contains(.shift) { flags.insert(.shift) }
        if shortcut.modifiers.contains(.command) { flags.insert(.command) }
        self.init(title: title, chord: ShortcutCatalog.chord(key: String(shortcut.key.character), modifiers: flags))
    }

    init(_ title: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command) {
        self.init(title, KeyboardShortcut(key, modifiers: modifiers))
    }
}

extension View {
    /// `.keyboardShortcut`, listed in the ⌘/ overlay while the control is on screen. Use it for
    /// any control in the session window; a sheet or popover is its own window, which the overlay
    /// never covers, so plain `.keyboardShortcut` is right there. Nil binds and lists nothing.
    func screenShortcut(_ title: String, _ shortcut: KeyboardShortcut?) -> some View {
        keyboardShortcut(shortcut).listsShortcuts(shortcut.map { [ShortcutItem(title, $0)] } ?? [])
    }

    /// Lists shortcuts bound some other way: a hidden button, `.onKeyPress`, or an AppKit view's
    /// `performKeyEquivalent`. Put it on the visible element they belong to, not on the hidden
    /// button. Where the chord works only with focus inside, the title says where.
    func listsShortcuts(_ items: [ShortcutItem]) -> some View {
        background(PaneMenuAnchor(registry: ScreenShortcuts.registry, value: items.isEmpty ? nil : items))
    }
}
