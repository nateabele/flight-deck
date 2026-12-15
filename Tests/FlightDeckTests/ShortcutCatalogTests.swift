import AppKit
import XCTest
@testable import FlightDeck

final class ShortcutCatalogTests: XCTestCase {
    private typealias Node = ShortcutCatalog.MenuNode

    private func item(_ title: String, _ key: String, _ mods: NSEvent.ModifierFlags = .command,
                      hidden: Bool = false) -> Node {
        Node(title: title, keyEquivalent: key, modifiers: mods, isHidden: hidden, children: [])
    }
    private func menu(_ title: String, _ children: [Node]) -> Node {
        Node(title: title, keyEquivalent: "", modifiers: [], isHidden: false, children: children)
    }

    func testChordOrdersModifiersLikeTheMenuBar() {
        XCTAssertEqual(ShortcutCatalog.chord(key: "v", modifiers: [.command, .shift, .option]), "⌥⇧⌘V")
        XCTAssertEqual(ShortcutCatalog.chord(key: "t", modifiers: [.command, .shift]), "⇧⌘T")
    }

    func testUppercaseKeyImpliesShift() {
        XCTAssertEqual(ShortcutCatalog.chord(key: "T", modifiers: .command), "⇧⌘T")
    }

    func testArrowsAndPunctuation() {
        let left = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        XCTAssertEqual(ShortcutCatalog.chord(key: left, modifiers: [.command, .control]), "⌃⌘←")
        XCTAssertEqual(ShortcutCatalog.chord(key: "[", modifiers: [.command, .shift]), "⇧⌘[")
        XCTAssertEqual(ShortcutCatalog.chord(key: "?", modifiers: .command), "⌘?")
    }

    func testReturnAndEscape() {
        XCTAssertEqual(ShortcutCatalog.chord(key: "\r", modifiers: .command), "⌘↩")
        XCTAssertEqual(ShortcutCatalog.chord(key: "\u{1B}", modifiers: .command), "⌘⎋")
    }

    func testForwardDelete() {
        let delete = String(Character(UnicodeScalar(NSDeleteFunctionKey)!))
        XCTAssertEqual(ShortcutCatalog.chord(key: delete, modifiers: .command), "⌘⌦")
    }

    func testFunctionKeys() {
        let f1 = String(Character(UnicodeScalar(NSF1FunctionKey)!))
        let f12 = String(Character(UnicodeScalar(NSF12FunctionKey)!))
        XCTAssertEqual(ShortcutCatalog.chord(key: f1, modifiers: .command), "⌘F1")
        XCTAssertEqual(ShortcutCatalog.chord(key: f12, modifiers: .command), "⌘F12")
    }

    func testGroupsFollowTopLevelMenusAndFlattenSubmenus() {
        let groups = ShortcutCatalog.groups(from: [
            menu("File", [item("New Session", "n"), menu("Open Recent", [item("Clear", "k")])]),
            menu("Edit", [item("Find…", "f")]),
        ])
        XCTAssertEqual(groups.map(\.title), ["File", "Edit"])
        XCTAssertEqual(groups[0].items.map(\.title), ["New Session", "Clear"])
    }

    func testItemsWithoutAChordHiddenItemsAndEmptyMenusAreDropped() {
        let groups = ShortcutCatalog.groups(from: [
            menu("File", [item("About", ""), item("Secret", "s", hidden: true), item("Close", "w")]),
            menu("Window", [item("Zoom", "")]),
        ])
        XCTAssertEqual(groups.map(\.title), ["File"])
        XCTAssertEqual(groups[0].items.map(\.title), ["Close"])
    }

    /// The overlay lists what Flight Deck adds. The chords every Mac app has (Copy, Undo, Quit,
    /// Minimize…) filled a third of it and buried the app's own (shortcut audit, 2026-12-14);
    /// the menus still show them. Matched by action, not title, so "Hide Flight Deck" and a
    /// localized "Copier" are caught the same way.
    func testStandardMacItemsAreDroppedByAction() {
        func standard(_ title: String, _ key: String, _ action: String,
                      _ mods: NSEvent.ModifierFlags = .command) -> Node {
            Node(title: title, keyEquivalent: key, modifiers: mods, isHidden: false, children: [], action: action)
        }
        let groups = ShortcutCatalog.groups(from: [
            menu("Flight Deck", [standard("Hide Flight Deck", "h", "hide:"),
                                 standard("Hide Others", "h", "hideOtherApplications:", [.command, .option]),
                                 standard("Quit Flight Deck", "q", "terminate:")]),
            menu("Edit", [standard("Undo", "z", "undo:"), standard("Redo", "Z", "redo:"),
                          standard("Cut", "x", "cut:"), standard("Copy", "c", "copy:"),
                          standard("Paste", "v", "paste:"), standard("Select All", "a", "selectAll:"),
                          standard("Emoji & Symbols", " ", "orderFrontCharacterPalette:", [.command, .control]),
                          standard("Paste as Plain Text", "v", "menuAction:", [.command, .shift, .option])]),
            menu("Window", [standard("Minimize", "m", "performMiniaturize:")]),
            menu("Help", [standard("Flight Deck Help", "?", "showHelp:"),
                          standard("Keyboard Shortcuts", "/", "menuAction:")]),
        ])
        XCTAssertEqual(groups.map(\.title), ["Edit", "Help"])
        XCTAssertEqual(groups.flatMap(\.items).map(\.title), ["Paste as Plain Text", "Keyboard Shortcuts"])
    }

    /// SwiftUI's Settings item has no selector of its own (`menuAction:`, like every SwiftUI
    /// button), so it is recognised by ⌘, — the chord the HIG reserves for it.
    func testSettingsIsDroppedByItsReservedChord() {
        let groups = ShortcutCatalog.groups(from: [
            menu("Flight Deck", [Node(title: "Settings…", keyEquivalent: ",", modifiers: .command, isHidden: false,
                                      children: [], action: "menuAction:")]),
        ])
        XCTAssertEqual(groups, [])
    }

    /// An alternate (Close All under Close) shows only while ⌥ is held; listed, it reads as a
    /// separate command and doubles a row.
    func testAlternateItemsAreDropped() {
        let groups = ShortcutCatalog.groups(from: [
            menu("File", [item("Close Session", "w"),
                          Node(title: "Close All", keyEquivalent: "w", modifiers: [.command, .option], isHidden: false,
                               children: [], isAlternate: true)]),
        ])
        XCTAssertEqual(groups.flatMap(\.items).map(\.title), ["Close Session"])
    }

    /// The NSMenu adapter is what the overlay reads: without the selector and the alternate flag
    /// the two filters above see nothing to filter on.
    func testTheMenuAdapterCarriesTheActionAndAlternateFlag() {
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "")
        let closeAll = file.addItem(withTitle: "Close All", action: NSSelectorFromString("closeAll:"), keyEquivalent: "w")
        closeAll.keyEquivalentModifierMask = [.command, .option]
        closeAll.isAlternate = true
        let top = NSMenuItem()
        top.submenu = file

        let children = ShortcutCatalog.MenuNode(topLevel: top).children
        XCTAssertEqual(children.map(\.action), ["performClose:", "closeAll:"])
        XCTAssertEqual(children.map(\.isAlternate), [false, true])
        XCTAssertEqual(ShortcutCatalog.groups(from: [ShortcutCatalog.MenuNode(topLevel: top)]), [])
    }

    // MARK: - On Screen

    func testOnScreenShortcutsLeadAndAreNotRepeated() {
        let menus = ShortcutCatalog.groups(from: [menu("Edit", [item("Find…", "f")])])
        let search = ShortcutItem("Search Tasks", "f")
        let groups = ShortcutCatalog.groups(onScreen: [search, search, ShortcutItem(title: "Find…", chord: "⌘F")], menus: menus)
        XCTAssertEqual(groups.map(\.title), ["On Screen", "Edit"])
        XCTAssertEqual(groups.first?.items, [search], "the same control twice, or a menu's own row, is one row")
        XCTAssertEqual(ShortcutCatalog.groups(onScreen: [], menus: menus), menus, "nothing on screen, no empty group")
    }

    func testShortcutItemSpellsSwiftUIChords() {
        XCTAssertEqual(ShortcutItem("Trash", .delete).chord, "⌘⌫")
        XCTAssertEqual(ShortcutItem("Triage", .return).chord, "⌘↩")
        XCTAssertEqual(ShortcutItem("Inspector", "i", [.command, .option]).chord, "⌥⌘I")
        XCTAssertEqual(ShortcutItem("Fold", .leftArrow, [.command, .option]).chord, "⌥⌘←")
        XCTAssertEqual(ShortcutItem("Done", .cancelAction).chord, "⎋")
        XCTAssertEqual(ShortcutItem("Approve", .defaultAction).chord, "↩")
    }

    /// Only what a person can see counts: a control hidden, scrolled out, or clipped away by a
    /// closed column is still in the window.
    @MainActor
    func testOnlyVisibleControlsInTheWindowCount() {
        func window() -> NSWindow {
            let w = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 200, height: 100),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            return w
        }
        let here = window(), elsewhere = window()
        let registry = PaneMenuRegistry<String>()
        func add(_ name: String, to w: NSWindow, frame: NSRect = NSRect(x: 0, y: 0, width: 20, height: 20)) -> NSView {
            let view = NSView(frame: frame)
            w.contentView!.addSubview(view)
            registry.register(name, anchor: view)
            return view
        }
        let first = add("first", to: here), second = add("second", to: here)
        let other = add("other window", to: elsewhere)
        let hidden = add("hidden", to: here)
        hidden.isHidden = true
        let collapsed = add("collapsed", to: here, frame: .zero)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 1000))
        scroll.documentView = document
        here.contentView!.addSubview(scroll)
        let scrolledOut = NSView(frame: NSRect(x: 0, y: 900, width: 20, height: 20))
        document.addSubview(scrolledOut)
        registry.register("scrolled out", anchor: scrolledOut)

        XCTAssertEqual(registry.visibleValues(in: here), ["first", "second"])
        document.scroll(NSPoint(x: 0, y: 880))
        XCTAssertEqual(registry.visibleValues(in: here), ["first", "second", "scrolled out"])
        XCTAssertEqual(registry.visibleValues(in: nil), [])
        withExtendedLifetime([first, second, other, hidden, collapsed, scrolledOut]) {}
    }

    func testFilterMatchesTitleCaseInsensitively() {
        let groups = ShortcutCatalog.groups(from: [menu("File", [item("New Session", "n"), item("Close", "w")])])
        XCTAssertEqual(ShortcutCatalog.filter(groups, query: "sess").first?.items.map(\.title), ["New Session"])
    }

    func testFilterMatchesChordText() {
        let groups = ShortcutCatalog.groups(from: [menu("File", [item("New Session", "n"), item("Close", "w")])])
        XCTAssertEqual(ShortcutCatalog.filter(groups, query: "⌘N").first?.items.map(\.title), ["New Session"])
    }

    func testFilterDropsGroupsLeftEmptyAndBlankQueryKeepsAll() {
        let groups = ShortcutCatalog.groups(from: [
            menu("File", [item("Close", "w")]), menu("Edit", [item("Find…", "f")]),
        ])
        XCTAssertEqual(ShortcutCatalog.filter(groups, query: "find").map(\.title), ["Edit"])
        XCTAssertEqual(ShortcutCatalog.filter(groups, query: "  "), groups)
    }

    /// The application menu's `NSMenuItem` carries no title of its own — AppKit draws the bar
    /// from its submenu's title instead — so a top-level node built the same way as a nested one
    /// would head the overlay's first group with a blank string.
    func testTopLevelNodeFallsBackToTheSubmenuTitle() {
        let appMenuItem = NSMenuItem()
        // Explicit, not asserted-and-assumed: bare `NSMenuItem()`'s own default title is an
        // AppKit implementation detail, not something this test is about — in this headless
        // xctest host it is occasionally the class name `"NSMenuItem"` rather than `""`
        // (order-dependent, seen flaking under the full suite), which made an assertion on the
        // untouched default read as a false failure of the fallback logic below.
        appMenuItem.title = ""
        let appMenu = NSMenu(title: "Flight Deck")
        appMenu.addItem(withTitle: "Quit Flight Deck", action: nil, keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let node = ShortcutCatalog.MenuNode(topLevel: appMenuItem)

        XCTAssertEqual(node.title, "Flight Deck")
        XCTAssertEqual(node.children.map(\.title), ["Quit Flight Deck"])
    }

    /// No submenu, or a submenu with no title of its own (an empty string, not merely absent):
    /// the item's own title is all there is, so it wins.
    func testTopLevelNodeFallsBackToItsOwnTitleWhenTheSubmenuHasNone() {
        let plain = NSMenuItem()
        plain.title = "File"

        XCTAssertEqual(ShortcutCatalog.MenuNode(topLevel: plain).title, "File")

        plain.submenu = NSMenu(title: "")
        XCTAssertEqual(ShortcutCatalog.MenuNode(topLevel: plain).title, "File")
    }

    // MARK: - Glass overlay layout helpers

    private func group(_ title: String, _ count: Int) -> ShortcutGroup {
        ShortcutGroup(title: title, items: (0..<count).map { ShortcutItem(title: "\(title)\($0)", chord: "⌘\($0)") })
    }

    /// Each modifier is its own keycap and the key is one more, so "⌥⇧⌘V" draws as four caps.
    func testKeycapsSplitModifiersFromTheKey() {
        XCTAssertEqual(ShortcutCatalog.keycaps(for: "⌥⇧⌘V"), ["⌥", "⇧", "⌘", "V"])
        XCTAssertEqual(ShortcutCatalog.keycaps(for: "⌃⌘←"), ["⌃", "⌘", "←"])
    }

    /// A multi-character key name stays one cap rather than splitting into letters.
    func testKeycapsKeepAMultiCharacterKeyWhole() {
        XCTAssertEqual(ShortcutCatalog.keycaps(for: "⌘F12"), ["⌘", "F12"])
        XCTAssertEqual(ShortcutCatalog.keycaps(for: "⇧Space"), ["⇧", "Space"])
    }

    func testKeycapsOfABareModifierOrEmptyChord() {
        XCTAssertEqual(ShortcutCatalog.keycaps(for: "⌘"), ["⌘"])
        XCTAssertEqual(ShortcutCatalog.keycaps(for: ""), [])
    }

    /// Menu order is kept (left column reads first) and the split lands where the two columns'
    /// heights are closest: [2, 6] | [3, 3] beats every other contiguous cut.
    func testTwoColumnsBalanceHeightsWithoutReordering() {
        let groups = [group("A", 2), group("B", 6), group("C", 3), group("D", 3)]
        let columns = ShortcutCatalog.twoColumns(groups)
        XCTAssertEqual(columns.map { $0.map(\.title) }, [["A", "B"], ["C", "D"]])
    }

    func testTwoColumnsWithOneGroupLeavesTheRightEmpty() {
        let columns = ShortcutCatalog.twoColumns([group("A", 4)])
        XCTAssertEqual(columns.map { $0.map(\.title) }, [["A"], []])
    }

    func testTwoColumnsOfNothing() {
        XCTAssertEqual(ShortcutCatalog.twoColumns([]).map(\.count), [0, 0])
    }

    /// Known menus get a matching symbol; anything else (a new CommandMenu, the app menu under
    /// whatever the app is called) gets the generic command glyph rather than no icon.
    func testGroupSymbols() {
        XCTAssertEqual(ShortcutCatalog.symbol(forGroup: "Edit"), "pencil")
        XCTAssertEqual(ShortcutCatalog.symbol(forGroup: "Window"), "macwindow")
        XCTAssertEqual(ShortcutCatalog.symbol(forGroup: "Something New"), "command")
    }
}
