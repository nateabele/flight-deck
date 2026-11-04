import WebKit

/// The comp web view's content rule list (spec §18: "The Mac's live view needs the same rule list before P2b serves any page
/// an agent wrote"). The phone's list in the same shape: block every load, then un-block the one source the view reads. The
/// phone's source is `fdvisual:`; the Mac attachment loads the checkpoint's verified export folder with `loadFileURL`, so
/// its source is `file:` (and `loadFileURL`'s read access keeps that to the folder). `decidePolicyFor` sees navigations
/// only; this is what stops an `<img>`, a stylesheet, a font or a fetch to the network.
enum CanvasAttachmentRules {
    static let identifier = "io.radify.flightdeck.canvas-attachment.v1"
    static let json = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}}]
    """
    @MainActor static func compile() async -> WKContentRuleList? {
        if let cached { return cached }
        cached = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json)
        return cached
    }
    /// Compiled once per launch.
    @MainActor private(set) static var cached: WKContentRuleList?
}

/// How the attachment's web view is configured: a store that writes nothing, and the rule list.
enum CanvasAttachmentWebConfig {
    @MainActor static func make(rules: WKContentRuleList?) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let rules { configuration.userContentController.add(rules) }
        return configuration
    }
}
