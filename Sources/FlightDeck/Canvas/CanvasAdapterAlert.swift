import AppKit

/// The real question before a project's own code runs in a canvas. `NSAlert`, like the project-close
/// confirmation: it names the project, the build folder and the exact bundle (its hash), and Cancel is the
/// default so a stray Return runs nothing. Nothing else in the app shows this; tests inject a double instead
/// (`CanvasAdapterPrompting`), so this view is covered by the GUI checklist in docs/CANVAS.md.
@MainActor
final class CanvasAdapterAlertPrompter: CanvasAdapterPrompting {
    /// A headless context can fall back to a modal run rather than trapping on a nil window.
    var window: () -> NSWindow? = { NSApp.keyWindow }

    func confirm(project: String, buildDir: String, bundleHash: String) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Run the code of “\(project)” in Canvas?"
        alert.informativeText = """
            An agent asked Canvas to run the project's built preview from “\(buildDir)”. It is the project's own \
            code, and it runs in an isolated view with no network access and no access to your files.

            Bundle: \(bundleHash)

            Allow remembers this exact build for this canvas. A rebuilt or changed build asks again.
            """
        let allow = alert.addButton(withTitle: "Allow")
        let cancel = alert.addButton(withTitle: "Cancel")
        allow.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        let response: NSApplication.ModalResponse
        if let window = window() {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        return response == .alertFirstButtonReturn
    }
}
