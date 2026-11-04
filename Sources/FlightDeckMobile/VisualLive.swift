import FleetKit
import Observation
import SwiftUI
import UIKit
import WebKit

/// What a revision runs as on the phone (wave 2 stream B): a comp's exported page, or a diagram's
/// Mermaid source, which `VisualSchemeHandler` turns into the shared page at the revision's root.
/// A revision with neither has nothing to run, and the phone says so instead of showing a picture.
enum VisualLiveEntry: Equatable {
    /// An html file of the revision (`VisualViewerModel.entryPath`).
    case page(String)
    /// The `.mmd` the page is drawn from: `diagram.mmd`, else the first by name.
    case diagram(String)

    static func of(_ files: [WireVisualFile]) -> VisualLiveEntry? {
        if let page = VisualViewerModel.entryPath(in: files) { return .page(page) }
        let sources = files.map(\.path).filter { $0.lowercased().hasSuffix(".mmd") && !$0.contains("/") }.sorted()
        if sources.contains("diagram.mmd") { return .diagram("diagram.mmd") }
        return sources.first.map(Self.diagram)
    }

    /// The URL the card and the viewer load: the page, or the diagram's page at the revision root,
    /// with the state as the fragment (a comp's CSS may key off `:target`) and the size as the
    /// query. Neither changes which file is served.
    static func url(for ref: WireVisualRef, state: String?, size: String?) -> URL? {
        guard let entry = ref.files.flatMap(of) else { return nil }
        let path: String
        switch entry {
        case .page(let p): path = p
        case .diagram: path = ""
        }
        return VisualSchemeHandler.url(visualID: ref.id, revision: ref.revision, path: path, fragment: state,
                                       query: size.map { "size=\($0)" })
    }
}

/// Which cards hold a live web view: at most `limit`, the rest wait in the order they asked. Apart
/// from SwiftUI so it can be tested; `VisualLivePool` is the app's instance.
struct VisualLivePolicy<Key: Hashable> {
    let limit: Int
    private(set) var live: [Key] = []
    private(set) var waiting: [Key] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func isLive(_ key: Key) -> Bool { live.contains(key) }

    /// True if `key` is live now; otherwise it waits for a slot.
    mutating func request(_ key: Key) -> Bool {
        if live.contains(key) { return true }
        if live.count < limit {
            live.append(key)
            return true
        }
        if !waiting.contains(key) { waiting.append(key) }
        return false
    }

    /// `key` gives its slot back, or stops waiting. Returns the waiter that took the slot, if one did.
    @discardableResult
    mutating func release(_ key: Key) -> Key? {
        waiting.removeAll { $0 == key }
        guard let i = live.firstIndex(of: key) else { return nil }
        live.remove(at: i)
        guard !waiting.isEmpty else { return nil }
        let next = waiting.removeFirst()
        live.append(next)
        return next
    }
}

extension EnvironmentValues {
    /// The pool a card asks for its web view; nil is the app's (`VisualLivePool.shared`).
    @Entry var visualLivePool: VisualLivePool? = nil
}

/// The app's live web views for plan cards. A card asks when it comes on screen and gives the
/// slot back when it leaves, so a plan with many visuals runs at most `limit` web content
/// processes for its cards (the full-screen viewer's one is on top of these).
@MainActor
@Observable
final class VisualLivePool {
    /// Measured on the simulator with an 8-visual plan (report B, "Live cards"): a phone screen
    /// shows two or three cards and the lazy stack builds one ahead.
    static let defaultLimit = 4
    static let shared = VisualLivePool(limit: defaultLimit)

    private var policy: VisualLivePolicy<UUID>

    init(limit: Int) { policy = VisualLivePolicy(limit: limit) }

    func isLive(_ card: UUID) -> Bool { policy.isLive(card) }
    var liveCount: Int { policy.live.count }

    func request(_ card: UUID) { _ = policy.request(card) }
    func release(_ card: UUID) { policy.release(card) }
}

/// The web view a visual runs in, in a card or full screen. **Locked down on purpose**: built
/// from `VisualWebConfig.makeConfiguration` (a non-persistent store, the `fdvisual:` handler as
/// its only source, the content rule list, `lockdownScript` in every frame), every navigation to
/// another scheme cancelled, new windows refused, and the camera and microphone denied.
///
/// `interactive` is the viewer: the page takes touches, pinches and pans. A card's view is not:
/// it draws live, and a tap on it opens the viewer.
struct VisualWebView: UIViewRepresentable {
    let url: URL
    let handler: VisualSchemeHandler
    let rules: WKContentRuleList?
    var interactive = true
    /// Called once the page has loaded (or failed to), so a card can take its placeholder away.
    var onLoad: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func make(handler: VisualSchemeHandler, rules: WKContentRuleList?, interactive: Bool, coordinator: Coordinator) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: VisualWebConfig.makeConfiguration(handler: handler, rules: rules))
        web.navigationDelegate = coordinator
        web.uiDelegate = coordinator
        web.isInspectable = false
        web.isOpaque = false
        web.backgroundColor = .clear
        if !interactive {
            web.isUserInteractionEnabled = false
            web.scrollView.isScrollEnabled = false
            web.scrollView.bounces = false
        }
        return web
    }

    func makeUIView(context: Context) -> WKWebView {
        let web = Self.make(handler: handler, rules: rules, interactive: interactive, coordinator: context.coordinator)
        context.coordinator.onLoad = onLoad
        context.coordinator.shown = url
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.onLoad = onLoad
        guard context.coordinator.shown != url else { return }
        context.coordinator.shown = url
        web.load(URLRequest(url: url))
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.stopLoading()
        coordinator.onLoad = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var shown: URL?
        var onLoad: (() -> Void)?
        private(set) var finished = false

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(VisualSchemeHandler.allowsNavigation(to: navigationAction.request.url) ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { loaded() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { loaded() }

        private func loaded() {
            finished = true
            onLoad?()
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
            decisionHandler(VisualWebConfig.mediaCaptureDecision)
        }
    }
}
