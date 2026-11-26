import FleetKit
import Observation
import SwiftUI
import UIKit
import WebKit

/// Serves a revision to a visual's web view, in a card or the viewer (V-R2). **The web view's only
/// door to bytes**, so what it refuses is what a page cannot reach:
/// - `fdvisual://<id>/r<n>/<path>`: a file the ref lists, in the cache with the content the ref
///   promised;
/// - `fdvisual://<id>/r<n>/`, for a diagram only: the shared Mermaid page (`MermaidPageShell`),
///   built here from the cached source;
/// - `fdvisual://<id>/lib/mermaid.min.js` and `lib/fd-mermaid.js`, for a diagram only: the
///   library from the app bundle, hash-checked against its manifest (`MermaidLibrary`), and the
///   page's bootstrap. Never from the Mac, never from the network.
///
/// Anything else, `..`, another visual or revision and other schemes included, is refused. No
/// request ever leaves the phone for it.
final class VisualSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "fdvisual"

    enum Resolution: Equatable {
        case file(Data, mime: String)
        case refused
    }

    /// nil for an inline diagram, which has no files to serve.
    private let cache: VisualCache?
    private let visualID: String
    private let revision: Int
    private let files: [String: WireVisualFile]
    /// The diagram source a page at the revision root is drawn from; nil for anything else.
    private let diagram: WireVisualFile?
    /// A plan's inline diagram (`PlanDiagram`): the page at the root is drawn from this text, and
    /// the handler serves nothing but that page and the library.
    private let inlineSource: String?
    /// The vendored library by name; nil refuses it. The default is the bundled, hash-checked copy.
    private let library: @Sendable (String) -> Data?
    /// Hears every URL this handler answers with bytes; a test's ear, nil in the app.
    var served: ((URL) -> Void)?

    init(cache: VisualCache, visualID: String, revision: Int, files: [WireVisualFile],
         library: @escaping @Sendable (String) -> Data? = { VisualSchemeHandler.bundledLibrary($0) }) {
        self.cache = cache
        self.visualID = visualID
        self.revision = revision
        self.files = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        if case .diagram(let path) = VisualLiveEntry.of(files) { diagram = self.files[path] } else { diagram = nil }
        inlineSource = nil
        self.library = library
    }

    /// The handler for a plan's inline diagram: `fdvisual://inline/r1/` is the page drawn from
    /// `source`, `fdvisual://inline/lib/…` the bundled library; everything else is refused.
    init(inlineDiagram source: String, library: @escaping @Sendable (String) -> Data? = { VisualSchemeHandler.bundledLibrary($0) }) {
        cache = nil
        visualID = Self.inlineHost
        revision = 1
        files = [:]
        diagram = nil
        inlineSource = source
        self.library = library
    }

    static let inlineHost = "inline"
    /// The page of an inline diagram's handler.
    static var inlinePage: URL { url(visualID: inlineHost, revision: 1, path: "") }

    /// `mermaid.min.js` from the app bundle when it passes its hash check, else nothing. The
    /// manifest and the license beside it are never served.
    static func bundledLibrary(_ name: String) -> Data? {
        guard name == MermaidLibrary.fileName, case .success(let loaded) = MermaidLibrary.bundled else { return nil }
        return loaded.data
    }

    /// The URL of one of a revision's files; `fragment` and `query` are the viewer's state and
    /// size switches and never change which file is served.
    static func url(visualID: String, revision: Int, path: String, fragment: String? = nil, query: String? = nil) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = visualID
        c.path = "/r\(revision)/" + path
        c.query = query
        c.fragment = fragment
        return c.url ?? URL(string: "about:blank")!
    }

    /// The pure decision: bytes and type for `url`, or a refusal.
    func resolve(_ url: URL) -> Resolution {
        guard url.scheme == Self.scheme, url.host == visualID,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .refused }
        // Segments are split on the raw path, so `lib`, `r<n>` and the root are matched as sent. The
        // joined file path is then decoded, and must be a listed file and contain no `..`.
        let parts = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0].isEmpty else { return .refused }
        if parts[1] == "lib" {
            guard diagram != nil || inlineSource != nil, parts.count == 3 else { return .refused }
            return libraryFile(parts[2])
        }
        guard parts[1] == "r\(revision)" else { return .refused }
        let path = parts.dropFirst(2).joined(separator: "/")
        if path.isEmpty {
            if let inlineSource { return diagramPage(text: inlineSource, size: c.queryItems?.first { $0.name == "size" }?.value) }
            guard let diagram else { return .refused }
            return diagramPage(diagram, size: c.queryItems?.first { $0.name == "size" }?.value)
        }
        guard let path = path.removingPercentEncoding, !path.split(separator: "/").contains(".."),
              let file = files[path], let cache,
              let data = cache.data(for: VisualKey(visualID: visualID, revision: revision, path: path), sha256: file.sha256)
        else { return .refused }
        return .file(data, mime: Self.mime(path))
    }

    private func libraryFile(_ name: String) -> Resolution {
        if name == MermaidPageShell.bootstrapName { return .file(Data(MermaidPageShell.bootstrap.utf8), mime: "text/javascript") }
        guard name == MermaidLibrary.fileName, let data = library(name) else { return .refused }
        return .file(data, mime: "text/javascript")
    }

    /// The Mac's page (`MermaidPageShell`), fitted to the view. The library is checked before the
    /// source is handed over: a page that cannot draw safely says why instead.
    private func diagramPage(_ source: WireVisualFile, size: String?) -> Resolution {
        guard let data = cache?.data(for: VisualKey(visualID: visualID, revision: revision, path: source.path), sha256: source.sha256),
              let text = String(data: data, encoding: .utf8) else { return .refused }
        return diagramPage(text: text, size: size)
    }

    private func diagramPage(text: String, size: String?) -> Resolution {
        func page(_ source: String?, error: String? = nil) -> Resolution {
            let html = MermaidPageShell.html(source: source, state: nil, size: size, width: size.map(VisualSizeWidth.width), error: error,
                                             libraryURL: Self.libraryURL(visualID: visualID, name: MermaidLibrary.fileName),
                                             bootstrapURL: Self.libraryURL(visualID: visualID, name: MermaidPageShell.bootstrapName), fit: true)
            return .file(Data(html.utf8), mime: "text/html")
        }
        guard library(MermaidLibrary.fileName) != nil else {
            return page(nil, error: "The bundled Mermaid library failed its integrity check.")
        }
        return page(text)
    }

    /// `fdvisual://<id>/lib/<name>`: on the visual's own host, so the page and its script share an
    /// origin; `lib` can never be a revision folder, which is always `r<n>`.
    static func libraryURL(visualID: String, name: String) -> String {
        var c = URLComponents()
        c.scheme = scheme
        c.host = visualID
        c.path = "/lib/" + name
        return c.url?.absoluteString ?? "about:blank"
    }

    /// The only navigations the viewer allows. The page itself: its own scheme, and the blank page a
    /// web view starts on. A frame: `about:srcdoc`, the canvas player's one frame shape (ManagedHTML's
    /// `<iframe sandbox="" srcdoc>`), and `about:blank`; never a URL, not even our own scheme, so a frame
    /// with `src` never loads. `targetIsMainFrame` nil is a new window, which is refused. Every other
    /// scheme (http, file, data, javascript, tel, ...) is cancelled, which is what turns the network
    /// off for the page.
    static func allowsNavigation(to url: URL?, targetIsMainFrame: Bool?) -> Bool {
        guard let url, let targetIsMainFrame else { return false }
        if targetIsMainFrame { return url.scheme == scheme || url.absoluteString == "about:blank" }
        return url.absoluteString == "about:srcdoc" || url.absoluteString == "about:blank"
    }

    static func mime(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": "text/html"
        case "css": "text/css"
        case "js", "mjs": "text/javascript"
        case "json": "application/json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "txt", "md": "text/plain"
        default: "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let url = urlSchemeTask.request.url
        guard let url, case .file(let data, let mime) = resolve(url) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        served?(url)
        // A policy on every response too: script, styles, fonts and fetches only from this scheme.
        let headers = [
            "Content-Type": mime,
            "Content-Length": String(data.count),
            "X-Content-Type-Options": "nosniff",
            "Content-Security-Policy": VisualWebConfig.contentSecurityPolicy,
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

/// How the viewer's web view is locked down, in one place so a test can pin it.
///
/// An interactive comp runs its JavaScript. The page still reaches nothing but the revision's own
/// bytes, by four layers that each stand alone: the content rule list (every load that is not
/// `fdvisual:`), this policy (where script, styles and fetches may come from), the navigation
/// rule (`VisualSchemeHandler.allowsNavigation`) and `lockdownScript` (the APIs neither of the
/// first two can see: WebRTC, workers, the camera, and a child frame's fresh globals). Nothing in
/// the page can call the app: no message handlers, no inspector, a store that writes nothing.
enum VisualWebConfig {
    /// Sent on every `fdvisual:` response. Inline script is allowed because a comp export is
    /// often one self-contained page; every byte it can run came from the hash-checked cache.
    static let contentSecurityPolicy = "default-src 'none'; img-src fdvisual: data:; style-src fdvisual: 'unsafe-inline'; font-src fdvisual: data:; "
        + "script-src fdvisual: 'unsafe-inline'; connect-src fdvisual:; media-src fdvisual:; "
        + "worker-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"

    /// Runs before any page script, in every frame. It removes the ways out that the rule list
    /// and the policy do not cover: WebRTC (ICE and TURN traffic is not a load either of them
    /// sees), sockets, server events and beacons (also blocked by the rules; removed so a comp
    /// fails fast), workers, the camera, microphone and location, and the window of a child
    /// frame, whose fresh globals would otherwise bring all of these back.
    ///
    /// It also closes the ways page script could make a shadow root the frame refusal cannot see, with the same locked
    /// definitions: `attachShadow` always makes an open root and marks its host (`data-fd-shadow`), so the refusal watches it;
    /// `setHTMLUnsafe` (element and shadow root) and `Document.parseHTMLUnsafe` parse without declarative shadow roots
    /// (`innerHTML` and `DOMParser`); `document.write` and `writeln` do nothing. Each captures what it calls at document start,
    /// so a page that replaces `Reflect.apply`, `String` or a prototype method later changes none of them.
    static let lockdownScript = """
    (() => {
      const gone = (o, k) => { try { Object.defineProperty(o, k, { value: undefined, writable: false, configurable: false }); } catch (e) {} };
      for (const k of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'RTCSessionDescription',
                       'RTCIceCandidate', 'RTCRtpSender', 'RTCRtpReceiver', 'RTCRtpTransceiver',
                       'WebSocket', 'EventSource', 'Worker', 'SharedWorker', 'ServiceWorker', 'WebTransport']) gone(window, k);
      for (const k of ['mediaDevices', 'geolocation', 'sendBeacon', 'serviceWorker', 'getUserMedia', 'webkitGetUserMedia']) gone(Navigator.prototype, k);
      for (const p of [HTMLIFrameElement.prototype, HTMLFrameElement.prototype, HTMLObjectElement.prototype, HTMLEmbedElement.prototype]) {
        gone(p, 'contentWindow'); gone(p, 'contentDocument'); gone(p, 'getSVGDocument');
      }
      const lock = (o, k, value) => { try { Object.defineProperty(o, k, { value, writable: false, configurable: false }); } catch (e) {} };
      const apply = Reflect.apply, text = String, Parser = DOMParser, parse = DOMParser.prototype.parseFromString;
      const setAttribute = Element.prototype.setAttribute, attach = Element.prototype.attachShadow;
      const elementHTML = Object.getOwnPropertyDescriptor(Element.prototype, 'innerHTML').set;
      const shadowHTML = Object.getOwnPropertyDescriptor(ShadowRoot.prototype, 'innerHTML').set;
      lock(Element.prototype, 'attachShadow', function attachShadow(init) {
        const options = { mode: 'open' };
        if (init && init.delegatesFocus) options.delegatesFocus = true;
        if (init && init.slotAssignment === 'manual') options.slotAssignment = 'manual';
        const root = apply(attach, this, [options]);
        apply(setAttribute, this, ['data-fd-shadow', '']);
        return root;
      });
      if (Element.prototype.setHTMLUnsafe) lock(Element.prototype, 'setHTMLUnsafe', function setHTMLUnsafe(html) { apply(elementHTML, this, [text(html)]); });
      if (ShadowRoot.prototype.setHTMLUnsafe) lock(ShadowRoot.prototype, 'setHTMLUnsafe', function setHTMLUnsafe(html) { apply(shadowHTML, this, [text(html)]); });
      if (Document.parseHTMLUnsafe) lock(Document, 'parseHTMLUnsafe', function parseHTMLUnsafe(html) { return apply(parse, new Parser(), [text(html), 'text/html']); });
      lock(Document.prototype, 'write', function write() {});
      lock(Document.prototype, 'writeln', function writeln() {});
    })();
    """

    /// The world the frame refusal runs in. It shares the page's DOM but none of its globals or prototypes, so nothing page
    /// script replaces reaches it.
    @MainActor static var refusalWorld: WKContentWorld { .world(name: "io.radify.flightdeck.visual-frame-refusal") }

    /// Refuses every frame but the canvas player's one shape, `<iframe sandbox="" srcdoc>` (no `src`, an empty sandbox token
    /// list). Any other `iframe`, and every `frame`, `object` and `embed`, is removed when it is added or changed, in the
    /// document and in every shadow root it can see: open ones, and every root `attachShadow` makes (the lockdown marks the
    /// host). It runs in `refusalWorld`, at document start, in every frame.
    ///
    /// What this guarantees: a refused frame is removed before its load can commit, so no script in it runs. WebKit has
    /// already asked the navigation policy about it by then (the request is made as the frame is inserted, before any script
    /// can run), and `VisualWebView.Coordinator` cancels a frame load whose frame is gone by the time it decides.
    ///
    /// What it cannot see: a closed declarative shadow root written in the page's own HTML. A frame there still loads no URL
    /// (the navigation rule) and reaches nothing (the rule list and the policy), but a script-running srcdoc in it runs.
    static let frameRefusalScript = """
    (() => {
      const frames = 'iframe, frame, object, embed';
      const allowed = (e) => e.localName === 'iframe' && !e.hasAttribute('src') && e.hasAttribute('sandbox') && e.getAttribute('sandbox').trim() === '';
      const refuse = (e) => { if (e.nodeType === 1 && e.matches(frames) && !allowed(e)) e.remove(); };
      const options = { childList: true, subtree: true, attributes: true, attributeFilter: ['src', 'sandbox', 'srcdoc', 'data', 'data-fd-shadow'] };
      const watched = new WeakSet();
      const watch = (root) => {
        if (!root || watched.has(root)) return;
        watched.add(root);
        observer.observe(root, options);
        sweep(root);
      };
      const sweep = (n) => {
        if (n.nodeType === 1) { refuse(n); if (n.shadowRoot) watch(n.shadowRoot); }
        if (!n.querySelectorAll) return;
        for (const e of n.querySelectorAll(frames)) refuse(e);
        for (const e of n.querySelectorAll('*')) if (e.shadowRoot) watch(e.shadowRoot);
      };
      const observer = new MutationObserver((records) => {
        for (const r of records) {
          if (r.type !== 'attributes') { for (const n of r.addedNodes) sweep(n); }
          else if (r.attributeName === 'data-fd-shadow') watch(r.target.shadowRoot);
          else refuse(r.target);
        }
      });
      observer.observe(document, options);
    })();
    """

    /// The navigation policy, decision by decision: `VisualSchemeHandler.allowsNavigation`, and for a frame's load, that the
    /// frame is still in the page. A frame the refusal removed has gone by the time this asks (its removal ran before any
    /// later task), so asking it anything in `refusalWorld` fails, and its load is cancelled.
    @MainActor static func decide(_ action: WKNavigationAction, in webView: WKWebView, _ decision: @escaping @MainActor (Bool) -> Void) {
        let frame = action.targetFrame
        decide(url: action.request.url, targetIsMainFrame: frame?.isMainFrame, check: { answer in
            guard let frame else { return answer(.failure(WKError(.javaScriptInvalidFrameTarget))) }
            webView.callAsyncJavaScript(framePresence, arguments: [:], in: frame, in: refusalWorld) { answer($0) }
        }, decision)
    }

    /// What the frame-presence check runs in the frame: it answers `framePresent`.
    static let framePresence = "return 'present'"
    static let framePresent = "present"

    /// The decision with the frame-presence check as a parameter, so a test can make it fail. The check runs only for a
    /// frame's load the rule allows; that load goes ahead only when the check answers `framePresent`. Every error (the frame
    /// gone, script refused, the process lost) and every other answer cancels it, as does a load with no target frame.
    @MainActor static func decide(url: URL?, targetIsMainFrame: Bool?, check: (@escaping @MainActor (Result<Any, any Error>) -> Void) -> Void,
                                  _ decision: @escaping @MainActor (Bool) -> Void) {
        guard VisualSchemeHandler.allowsNavigation(to: url, targetIsMainFrame: targetIsMainFrame) else { return decision(false) }
        guard targetIsMainFrame == false else { return decision(true) }
        // Fail closed: any error, any other answer, is a cancelled load.
        check { result in
            guard case .success(let answer) = result, answer as? String == framePresent else { return decision(false) }
            decision(true)
        }
    }

    /// The camera and microphone are refused without a prompt.
    static let mediaCaptureDecision: WKPermissionDecision = .deny

    /// Content-blocker rules. `decidePolicyFor` only sees navigations, never an `<img>`, a
    /// stylesheet, a font or an `@import`, so this is what stops those: block every URL, then
    /// un-block our own scheme.
    static let contentRuleListJSON = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},\
    {"trigger":{"url-filter":"^fdvisual:"},"action":{"type":"ignore-previous-rules"}}]
    """

    static let ruleListIdentifier = "io.radify.flightdeck.visual-viewer.v1"

    @MainActor private static var compiled: WKContentRuleList?

    /// Compiles the rules, once per launch: every card and the viewer share the one list. A failure
    /// is a failure to open the view, never a view without them.
    @MainActor static func compileRules() async -> WKContentRuleList? {
        if let compiled { return compiled }
        compiled = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: ruleListIdentifier, encodedContentRuleList: contentRuleListJSON)
        return compiled
    }

    /// Non-persistent store (nothing written to disk), our handler as the only source, script on
    /// behind `lockdownScript`.
    @MainActor static func makeConfiguration(handler: VisualSchemeHandler, rules: WKContentRuleList?) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(handler, forURLScheme: VisualSchemeHandler.scheme)
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.allowsInlineMediaPlayback = true
        config.userContentController.addUserScript(
            WKUserScript(source: lockdownScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController.addUserScript(
            WKUserScript(source: frameRefusalScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: refusalWorld))
        if let rules { config.userContentController.add(rules) }
        return config
    }
}

/// The viewer's state: which page it opens, and the state and size switches.
@MainActor
@Observable
final class VisualViewerModel {
    enum Phase: Equatable {
        case loading
        /// The files the page runs from are cached; the web view can load `entryURL`.
        case live
        /// The revision has nothing the phone can run (no page, no diagram source).
        case unsupported
        case failed
    }

    let intake: UUID
    let ref: WireVisualRef
    var state: String?
    var size: String?
    /// The Mac stores canvas comps (`comps`): a comp opens the export page of the chosen state and size.
    var comps = false
    private(set) var phase: Phase = .loading
    private(set) var rules: WKContentRuleList?
    /// The canvas player page, resolved once the files are on the phone (`VisualLoader.playerPage`); nil until then.
    private(set) var playerPage: String?
    @ObservationIgnored private let loader: VisualLoader?

    init(intake: UUID, ref: WireVisualRef, state: String?, size: String? = nil, loader: VisualLoader?) {
        self.intake = intake
        self.ref = ref
        self.state = state ?? VisualBlockStyle.state(for: ref)
        self.size = size ?? VisualBlockStyle.size(for: ref)
        self.loader = loader
    }

    /// A comp's page: the export's `index.html`, else the first html file under `export/` by name,
    /// else the first html file by name; nil when the revision has none (a diagram is drawn from its
    /// source instead, `VisualLiveEntry`).
    ///
    /// This is the layout V1 and V2 write: a comp's `export/` folder with its `index.html`. Nothing
    /// writes a page per state, so a state is never a file here, only the fragment on the one page.
    nonisolated static func entryPath(in files: [WireVisualFile]) -> String? {
        let pages = files.map(\.path).filter { $0.lowercased().hasSuffix(".html") }.sorted()
        if pages.contains("export/index.html") { return "export/index.html" }
        return pages.first { $0.hasPrefix("export/") } ?? pages.first
    }

    /// A canvas comp, on a Mac that stores them (`comps`): each state and size is its own page.
    var isComp: Bool { comps && CompExportPage.isComp(ref.files) }

    /// The page with the current state and size; a switch changes this and the web view loads it.
    var entryURL: URL? { VisualLiveEntry.url(for: ref, state: state, size: size, comps: comps, player: playerPage) }

    /// How wide the page is held for `size`, or nil for the whole screen: a size name the Mac draws
    /// at 390 points (`phone`) is centred at 390 on a wider screen, and one as wide as the screen or
    /// wider fills it.
    nonisolated static func pageWidth(size: String?, screen: CGFloat) -> CGFloat? {
        guard let size else { return nil }
        let width = CGFloat(VisualSizeWidth.width(size))
        return width < screen ? width : nil
    }

    func handler() -> VisualSchemeHandler? {
        guard let files = VisualLoader.liveFiles(ref) else { return nil }
        return VisualSchemeHandler(cache: loader?.cache ?? .shared, visualID: ref.id, revision: ref.revision, files: files)
    }

    /// Fetches the files the page runs from, so it runs from bytes already on the phone.
    func load() async {
        phase = .loading
        guard let loader else { phase = .failed; return }
        guard entryURL != nil else { phase = .unsupported; return }
        // Rules first, and fail closed: a web view that could load a subresource from the
        // network is never shown.
        rules = await VisualWebConfig.compileRules()
        guard rules != nil else { phase = .failed; return }
        guard await loader.ensureLive(intake: intake, ref: ref) else { phase = .failed; return }
        playerPage = await loader.playerPage(for: ref)
        phase = .live
    }
}

/// The full-screen viewer: the revision live, a comp's page or a diagram, in a web view that can
/// reach nothing but the bytes already on the phone, with state and size switches. A diagram is
/// pinched and panned like any page.
struct VisualViewerScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.visualLoader) private var loader
    @Environment(\.visualComps) private var comps
    @State private var model: VisualViewerModel?
    let intake: UUID
    let ref: WireVisualRef
    let initialState: String?
    var initialSize: String?

    var body: some View {
        NavigationStack {
            Group {
                if let model { content(model) } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))
            .navigationTitle(ref.id)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { if let model { switches(model) } }
            }
        }
        .task {
            let m = VisualViewerModel(intake: intake, ref: ref, state: initialState, size: initialSize, loader: loader)
            m.comps = comps
            model = m
            await m.load()
        }
    }

    @ViewBuilder private func content(_ model: VisualViewerModel) -> some View {
        switch model.phase {
        case .loading:
            ProgressView("Loading…")
        case .failed:
            VStack(spacing: 12) {
                Text("Couldn't load this visual.").font(.subheadline).foregroundStyle(.secondary)
                Button("Retry") { Task { await model.load() } }
            }
        case .unsupported:
            Text("This visual opens on the Mac.").font(.subheadline).foregroundStyle(.secondary)
        case .live:
            if let url = model.entryURL, let handler = model.handler() {
                VisualWebView(url: url, handler: handler, rules: model.rules)
                    // The size switch: a size narrower than the screen is that wide and centred, a wider one
                    // the full screen.
                    .frame(maxWidth: VisualViewerModel.pageWidth(size: model.size, screen: UIScreen.main.bounds.width) ?? .infinity)
            }
        }
    }

    @ViewBuilder private func switches(_ model: VisualViewerModel) -> some View {
        if ref.states.count > 1 || (ref.sizes ?? []).count > 1 {
            Menu {
                if ref.states.count > 1 {
                    Picker("State", selection: Binding(get: { model.state ?? "" }, set: { model.state = $0 })) {
                        ForEach(ref.states, id: \.self) { Text($0).tag($0) }
                    }
                }
                if (ref.sizes ?? []).count > 1 {
                    Picker("Size", selection: Binding(get: { model.size ?? "" }, set: { model.size = $0 })) {
                        ForEach(ref.sizes ?? [], id: \.self) { Text($0).tag($0) }
                    }
                }
            } label: { Label("View", systemImage: "slider.horizontal.3") }
        }
    }
}
