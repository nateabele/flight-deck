import AppKit

@MainActor final class CanvasWindow: NSWindowController, NSWindowDelegate {
    init(content: NSView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Flight Deck Canvas"; window.isReleasedWhenClosed = false
        super.init(window: window); window.delegate = self; window.contentView = content; window.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func windowShouldClose(_ sender: NSWindow) -> Bool { sender.orderOut(nil); return false }
}
