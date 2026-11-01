import AppKit
import ApplicationServices

// Shared by the XCTest GUI gates and the standalone WebKit harness (scripts/test-canvas-webkit.sh), like CanvasDeliveryChecks.

/// Real input for the Canvas GUI gates, which run on the dedicated UI-test Mac only (scripts/test-unit-remote.sh).
///
/// When the test process may post events to the HID tap (`CGPreflightPostEventAccess`), clicks and keys are PHYSICAL: they enter the
/// window server like a mouse and keyboard and reach whatever is under the pointer, front window and first responder included. When it
/// may not, the same gestures are posted as AppKit events to this application's own queue, which still run the real hit testing, button
/// tracking and key-equivalent handling but never touch the window server. Every GUI test names which it used, so a pass is never
/// mistaken for the other kind.
@MainActor enum GuiDriver {
    static var physical: Bool { CGPreflightPostEventAccess() }
    static var mode: String { physical ? "physical (HID CGEvent)" : "AppKit NSEvent queue (not physical)" }

    /// Delivers queued AppKit events. An XCTest process runs a CFRunLoop, not `NSApplication.run`, so events posted to the application sit in its queue
    /// until something dequeues them: this does, through the same `sendEvent` the application's own loop uses.
    static func pump(_ seconds: Double = 0.4) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
    /// Brings the app forward with `window` key, as a user's session would have it.
    static func front(_ window: NSWindow) async {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<40 where !(NSApp.isActive && window.isKeyWindow) { try? await Task.sleep(nanoseconds: 50_000_000); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
    }
    /// A point in CoreGraphics display coordinates (origin top left of the primary screen) for a point in a window's content.
    static func screenPoint(_ windowPoint: NSPoint, in window: NSWindow) -> CGPoint {
        let screen = window.convertPoint(toScreen: windowPoint), primary = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: screen.x, y: primary - screen.y)
    }
    static func center(of view: NSView) -> NSPoint {
        let rect = view.convert(view.bounds, to: nil); return NSPoint(x: rect.midX, y: rect.midY)
    }
    /// Click at a point in the window's coordinates (origin bottom left).
    static func click(at windowPoint: NSPoint, in window: NSWindow) async {
        if physical {
            let at = screenPoint(windowPoint, in: window)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 60_000_000)
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 60_000_000)
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
        } else {
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            }
            // Both are queued before either is delivered: a button's mouse-down runs its own tracking loop, which waits for the mouse-up.
            if let down = event(.leftMouseDown) { NSApp.postEvent(down, atStart: false) }
            if let up = event(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
            await pump(0.4)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
    }
    static func click(_ view: NSView) async { guard let window = view.window else { return }; await click(at: center(of: view), in: window) }
    /// One key, by virtual key code (36 is Return) and the character it types.
    static func key(_ code: UInt16, _ characters: String, in window: NSWindow) async {
        if physical {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)?.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 40_000_000)
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false)?.post(tap: .cghidEventTap)
        } else {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) { NSApp.postEvent(e, atStart: false) }
                await pump(0.1)
            }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
    /// Types text into the first responder.
    static func type(_ text: String, in window: NSWindow) async {
        for scalar in text.unicodeScalars {
            if physical {
                let units = Array(String(scalar).utf16)
                for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down); e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units); e?.post(tap: .cghidEventTap) }
                try? await Task.sleep(nanoseconds: 25_000_000)
            } else {
                (window.firstResponder as? NSTextView)?.insertText(String(scalar), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
    static func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        return ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap { buttons(in: $0) }
    }
    static func allButtons(in window: NSWindow) -> [NSButton] { buttons(in: window.contentView?.superview ?? window.contentView) }
    static func waitUntil(_ seconds: Double = 8, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if condition() { return true }; try? await Task.sleep(nanoseconds: 40_000_000) }
        return condition()
    }
    /// PNG of one of this process's windows, for the evidence folder (AppKit's own rendering of the view tree; web content may be blank in it).
    @discardableResult
    static func capture(_ window: NSWindow, name: String) -> String? {
        let folder = URL(fileURLWithPath: "/tmp/canvas-gui-evidence", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let view = window.contentView?.superview ?? window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let url = folder.appendingPathComponent(name + ".png")
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        try? data.write(to: url); return url.path
    }
    /// Windows of this process that are really on screen, as the window server lists them (not what AppKit believes).
    static var onScreenWindows: Int {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        return list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }.count
    }
}
