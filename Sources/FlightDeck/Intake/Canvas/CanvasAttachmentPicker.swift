import WebKit

/// The element picker of an attachment's web view, kept apart from SwiftUI so it can be driven on a real WKWebView.
/// Edit and annotate modes get a native click handler in an isolated content world (the page cannot see it) that reports which
/// element was clicked; read-only mode runs no script at all.
@MainActor final class CanvasAttachmentPicker: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let handlerName = "fdPick"
    static let script = """
    document.addEventListener('click', e => { const el = e.target.closest('[data-node-id]'); if (!el) return; e.preventDefault();
      window.webkit.messageHandlers.fdPick.postMessage(JSON.stringify({ nodeId: el.dataset.nodeId, text: (el.textContent || '').slice(0, 200) })); }, true);
    """
    var onPick: (String, String) -> Void
    var folder: URL?
    var didFinish: (() -> Void)?
    /// What the view is configured for now: `nil` until the first call.
    private(set) var interactive: Bool?
    init(onPick: @escaping (String, String) -> Void = { _, _ in }) { self.onPick = onPick }

    /// Makes the view match `interactive`, whatever it was before: installs the isolated script and handler for edit and annotate, and
    /// removes both again for read-only. Returns true when that changed anything, so the caller reloads the page (the script is
    /// injected at document end, and page JavaScript follows the mode through `decidePolicyFor`).
    @discardableResult
    func configure(_ view: WKWebView, interactive wanted: Bool) -> Bool {
        guard interactive != wanted else { return false }
        let controller = view.configuration.userContentController
        if interactive == true {
            controller.removeAllUserScripts()
            controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .defaultClient)
        }
        if wanted {
            controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            controller.add(self, contentWorld: .defaultClient, name: Self.handlerName)
        }
        let first = interactive == nil
        interactive = wanted
        return !first || wanted
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String, let value = try? CanvasJSON.parse(Data(body.utf8), maxBytes: 4096), let id = value["nodeId"]?.text else { return }
        onPick(id, value["text"]?.text ?? "")
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { didFinish?() }
    /// Whether a navigation may proceed: only a file inside the folder, or a sandboxed managed-HTML frame.
    nonisolated static func allows(_ url: URL?, folder: URL?) -> Bool {
        if url?.absoluteString == "about:srcdoc" || url?.absoluteString == "about:blank" { return true }
        guard let url, let folder else { return false }
        return url.isFileURL && url.standardizedFileURL.path.hasPrefix(folder.path + "/")
    }
    // The SDKs of Xcode 26 changed this requirement's closure type; a method written for the other one only "nearly matches" and is never
    // called, which for a confinement policy would silently allow everything. Both spellings, chosen by compiler.
    #if compiler(>=6.2)
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        // Page JavaScript only where the picker needs the document to be live; the page itself is script-less and its policy refuses scripts anyway.
        preferences.allowsContentJavaScript = interactive == true
        decisionHandler(Self.allows(action.request.url, folder: folder) ? .allow : .cancel, preferences)
    }
    #else
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.allowsContentJavaScript = interactive == true
        decisionHandler(Self.allows(action.request.url, folder: folder) ? .allow : .cancel, preferences)
    }
    #endif
}
