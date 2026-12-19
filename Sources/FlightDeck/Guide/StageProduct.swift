import AppKit
import SwiftUI
import WebKit

// The product the person asked for, running on this Mac, where the plan was.

/// Where the product's view may go. It is the person's own page and an agent wrote it: it gets no way
/// into the app, and no way to turn into somebody else's page inside it.
enum StageWebRules {
    enum Answer: Equatable { case load, openInBrowser, ask, refuse }

    /// The same three hosts as `StageRules`, checked again here because a page can go elsewhere by itself.
    static func isProduct(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "http", url.user == nil, url.password == nil,
              let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    /// `isClick` is a click or a key of the person's own in the last moment. A script can make a link
    /// report a click, and a page that opened browser windows by itself would be the app doing it.
    static func answer(to url: URL?, isMainFrame: Bool, isClick: Bool) -> Answer {
        if isProduct(url) { return .load }
        // Anything but a web address (a file, an app's own link, a script) goes nowhere.
        guard isMainFrame, let url, ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil else { return .refuse }
        return isClick ? .openInBrowser : .ask
    }

    /// "localhost:3000", the way a person would say it.
    static func name(of url: URL) -> String {
        let host = url.host(percentEncoded: false) ?? ""
        let bare = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return url.port.map { "\(bare):\($0)" } ?? bare
    }
}

/// One product's web view, kept while its tab is open so that a half-filled form survives a look at the plan.
@MainActor
final class StageBrowser: NSObject, ObservableObject {
    enum State: Equatable { case loading, shown, noAnswer, stopped }

    @Published private(set) var state = State.loading
    /// An address the page tried to go to by itself. The person decides.
    @Published var leaving: URL?

    private(set) var home: URL?
    private var showing = 0
    private var retry: Task<Void, Never>?
    private let retryEvery: Duration
    private let openExternally: (URL) -> Void

    /// Not made until there is something to show: a web view is three processes.
    private(set) lazy var view: WebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsMagnification = true
        return view
    }()

    /// Notes when the person last did something in the page.
    final class WebView: WKWebView {
        private(set) var lastActed = Date.distantPast
        override func mouseUp(with event: NSEvent) { lastActed = .now; super.mouseUp(with: event) }
        override func keyDown(with event: NSEvent) { lastActed = .now; super.keyDown(with: event) }
        override func otherMouseUp(with event: NSEvent) { lastActed = .now; super.otherMouseUp(with: event) }
    }

    init(retryEvery: Duration = .seconds(2), openExternally: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.retryEvery = retryEvery
        self.openExternally = openExternally
    }

    deinit { retry?.cancel() }

    /// `showing` counts the agent's calls. The address on show once more loads the page again, where the
    /// person is in it: they would not see a change otherwise. The same count is a view that came back.
    func show(_ url: URL, showing: Int = 0) {
        guard StageWebRules.isProduct(url) else { return }
        let isNews = showing != self.showing
        self.showing = showing
        guard url == home else {
            home = url
            return load(url)
        }
        if isNews { reload() }
    }

    func reload() {
        leaving = nil
        if state == .shown, view.url != nil { view.reloadFromOrigin() } else if let home { load(home) }
    }

    func leave(for url: URL) {
        leaving = nil
        openExternally(url)
    }

    func takeKeyboard() { view.window?.makeFirstResponder(view) }

    private func load(_ url: URL) {
        retry?.cancel()
        if state != .noAnswer { state = .loading }
        // Never from a cache: what it is for is seeing the change just made.
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    }

    /// The agent may have said "show" a moment before its server listens, so this asks again by itself.
    private func nothingAnswered() {
        state = .noAnswer
        retry?.cancel()
        retry = Task { [weak self, retryEvery] in
            try? await Task.sleep(for: retryEvery)
            guard !Task.isCancelled, let self, let home = self.home else { return }
            self.load(home)
        }
    }

    private func follow(_ action: WKNavigationAction, isMainFrame: Bool) -> Bool {
        let url = action.request.url
        let isClick = action.navigationType == .linkActivated && view.lastActed.timeIntervalSinceNow > -1
        switch StageWebRules.answer(to: url, isMainFrame: isMainFrame, isClick: isClick) {
        case .load: return true
        case .openInBrowser: if let url { openExternally(url) }
        case .ask: leaving = url
        case .refuse: break
        }
        return false
    }
}

/// The products on show, by tab, for as long as their tabs are open.
@MainActor
final class StageBrowsers: ObservableObject {
    private var byTab: [UUID: StageBrowser] = [:]

    func browser(for tab: UUID) -> StageBrowser {
        if let browser = byTab[tab] { return browser }
        let browser = StageBrowser()
        byTab[tab] = browser
        return browser
    }

    func keep(_ tabs: Set<UUID>) { byTab = byTab.filter { tabs.contains($0.key) } }
}

extension StageBrowser: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // A download would put a file of the page's choosing on the Mac, unasked.
        guard !action.shouldPerformDownload else { return decisionHandler(.cancel) }
        // No target frame is a new window, which `createWebViewWith` answers.
        guard let frame = action.targetFrame else { return decisionHandler(.allow) }
        decisionHandler(follow(action, isMainFrame: frame.isMainFrame) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(StageWebRules.isProduct(response.response.url) && response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        leaving = nil
        state = .shown
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let error = error as NSError
        // Cancelled by a newer load, or by the rules above: the page before it is still there.
        guard error.code != NSURLErrorCancelled, error.domain != "WebKitErrorDomain" else { return }
        nothingAnswered()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { state = .stopped }
}

extension StageBrowser: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if follow(action, isMainFrame: true) { webView.load(action.request) }
        return nil
    }

    // Without these two a page's "Order sent!" is never seen, and its "Are you sure?" is always answered no:
    // the product would look broken where it is not.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor () -> Void) {
        ask(message, cancels: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        ask(message, cancels: true, completionHandler)
    }

    private func ask(_ message: String, cancels: Bool, _ answer: @escaping @MainActor (Bool) -> Void) {
        guard let window = view.window else { return answer(false) }
        let alert = NSAlert()
        // Said to be the page's, so that it cannot pass for a question of Flight Deck's.
        alert.messageText = "Your product says"
        alert.informativeText = String(message.prefix(1000))
        alert.addButton(withTitle: "OK")
        if cancels { alert.addButton(withTitle: "Cancel") }
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
    }
}

// MARK: - Views

struct StageProduct: View {
    @ObservedObject var browser: StageBrowser
    let url: URL
    /// `GuideStage.showings`.
    let showing: Int
    /// The product's, from the plan.
    let name: String?
    let agent: String
    let cursor: StageItem?
    let act: (StageItem) -> Void

    var body: some View {
        VStack(spacing: 0) {
            StageBar {
                StageBarButton("Plan", symbol: "chevron.left", isOn: cursor == .toPlan) { act(.toPlan) }
                    .accessibilityLabel("Back to the plan")
                Spacer(minLength: 4)
                VStack(spacing: 0) {
                    Text(name ?? "Your product").stageFont(12.5, .semibold).foregroundStyle(.white).truncationMode(.tail)
                    Text("On this Mac. Only you can see it.").stageFont(11, .medium).foregroundStyle(.white.opacity(0.62))
                }
                .lineLimit(1)
                // The address means nothing to the person it is for, and is here for the one who asks.
                .help(url.absoluteString)
                .accessibilityElement(children: .ignore)
                // In the label: VoiceOver is given no value of an element whose children are ignored.
                .accessibilityLabel("\(name ?? "Your product"). On this Mac. Only you can see it. \(StageWebRules.name(of: url))")
                Spacer(minLength: 4)
                StageBarButton("", symbol: "arrow.clockwise", isOn: cursor == .reload) { act(.reload) }
                    .help("Reload").accessibilityLabel("Reload")
                StageOpenOutside(url: url, isOn: cursor == .openOutside) { act(.openOutside) }
            }
            if let leaving = browser.leaving { notice(leaving) }
            ZStack {
                StagePage(browser: browser)
                    .stageRing(cursor == .page, radius: 0, outset: -2)
                    .accessibilityLabel("Your product")
                if browser.state != .shown { waiting }
            }
        }
        .onAppear { browser.show(url, showing: showing) }
        .onChange(of: showing) { browser.show(url, showing: showing) }
        .onChange(of: url) { browser.show(url, showing: showing) }
    }

    private func notice(_ url: URL) -> some View {
        HStack(spacing: 10) {
            Text("This goes to \(url.host() ?? "another site"), outside your product.")
                .stageFont(12.5, .semibold).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Open in browser") { browser.leave(for: url) }.stageFont(12.5, .bold)
            Button { browser.leaving = nil } label: { Image(systemName: "xmark") }.stageFont(11, .bold).accessibilityLabel("Stay here")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color(red: 0.23, green: 0.08, blue: 0.02))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(StageColor.amber)
    }

    private var waiting: some View {
        let (title, detail): (String, String) = switch browser.state {
        case .stopped: ("The page stopped", "Something in it went wrong. Try it again, and tell \(agent) if it keeps happening.")
        case .noAnswer: ("Nothing to see yet", "Nothing answers at \(StageWebRules.name(of: url)). \(agent) may still be starting it. This page keeps trying.")
        case .loading, .shown: ("Opening it", "One moment.")
        }
        return ZStack(alignment: .top) {
            StageScene(sky: .day, takeoff: 0, clock: 0, hasPlane: true)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).stageFont(21, .black, wide: true).foregroundStyle(StageInk.day.ink)
                Text(detail).stageFont(14).lineSpacing(2).foregroundStyle(StageInk.day.soft).fixedSize(horizontal: false, vertical: true)
                if browser.state != .loading {
                    Button { act(.reload) } label: { EmptyView() }
                        .buttonStyle(StageKeyStyle(title: "Try again", size: 15, colors: .violet))
                        .frame(maxWidth: 170)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                        .accessibilityLabel("Try again")
                }
            }
            .padding(24)
            .frame(maxWidth: 420, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(StageInk.day.paper)
                    .background { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(StageInk.day.edge).offset(y: 7) }
            }
            .padding(22)
        }
        .clipped()
        .accessibilityElement(children: .contain)
    }
}

private struct StagePage: NSViewRepresentable {
    let browser: StageBrowser

    /// A container, because the web view outlives this view and is moved from one to the next.
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        let page = browser.view
        guard page.superview !== container else { return }
        page.frame = container.bounds
        page.autoresizingMask = [.width, .height]
        container.addSubview(page)
    }
}

/// The slim metal bar over the product.
struct StageBar<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.stageScale) private var scale

    var body: some View {
        HStack(spacing: 8) { content }
            .padding(.horizontal, 10)
            .frame(height: 42 * scale)
            .frame(maxWidth: .infinity)
            .background(Color(red: 0.11, green: 0.13, blue: 0.21))
    }
}

struct StageBarButton: View {
    let title: String, symbol: String, isOn: Bool
    let action: () -> Void
    @State private var isHovered = false

    init(_ title: String, symbol: String, isOn: Bool, action: @escaping () -> Void) {
        (self.title, self.symbol, self.isOn, self.action) = (title, symbol, isOn, action)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).stageFont(11, .bold)
                if !title.isEmpty { Text(title).stageFont(12.5, .bold) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(.white.opacity(isHovered ? 0.22 : 0.12)))
            .contentShape(Capsule())
            .stageRing(isOn, radius: 13, outset: 2)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
    }
}
