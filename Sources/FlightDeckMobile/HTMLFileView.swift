import FleetKit
import SwiftUI
import UIKit
import WebKit

/// The files on the Mac an HTML page opened from a transcript may load.
///
/// **The page's project, else its own folder.** A page links its stylesheets, scripts, images
/// and sibling pages relative to itself, and as often as not up a level (`../assets/site.css`),
/// so the page's folder alone breaks real pages. The project the session sits in is the widest
/// sensible root: everything a generated report or a built site links lives under it. A page
/// outside the project gets its own folder and what is under it.
///
/// A root-absolute reference (`/css/site.css`, what a page built for a web server writes) that
/// falls outside the root is read against the root instead, as a server at that root would.
struct HTMLFileScope: Equatable {
    let root: String

    init(entry: String, project: String?) {
        let entry = Self.normalize(entry)
        let folder = (entry as NSString).deletingLastPathComponent
        if let project = project.map(Self.normalize), project != "/", entry.hasPrefix(project + "/") {
            root = project
        } else {
            root = folder.isEmpty ? "/" : folder
        }
    }

    func contains(_ path: String) -> Bool {
        root == "/" ? path.hasPrefix("/") : (path == root || path.hasPrefix(root + "/"))
    }

    /// The absolute Mac path a request for `path` (a URL path, decoded) reads, or nil when it
    /// falls outside the scope either way.
    func file(for path: String) -> String? {
        let direct = Self.normalize(path)
        if contains(direct) { return direct }
        let rooted = Self.normalize(root + "/" + path)
        return contains(rooted) ? rooted : nil
    }

    /// `.` and `..` folded away, lexically. Not `NSString.standardizingPath`, which consults the
    /// phone's own filesystem (it drops `/private` when the phone has the shorter path) and so
    /// could rewrite a Mac path into a different one.
    static func normalize(_ path: String) -> String {
        var out: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !out.isEmpty { out.removeLast() }
            default: out.append(part)
            }
        }
        return "/" + out.joined(separator: "/")
    }
}

/// Serves an HTML page and every file it links from the Mac, through `file.read`, to the web
/// view that shows it.
///
/// **The URL is the Mac's path.** `fdfile://<session>/<absolute path>` — so the page's relative
/// references (`style.css`, `../img/a.png`, `other.html#part`) resolve in the web view exactly
/// as they would opened from disk on the Mac, and each arrives here as the path to read. A file
/// is read whole, a chunk at a time, before it is handed over; a page is mostly small files,
/// and WebKit wants a response before the body. `maxFileBytes` bounds one file.
@MainActor
final class HTMLFileSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "fdfile"
    static let maxFileBytes: Int64 = 48 * 1_048_576
    /// The most the handler keeps between loads (a back navigation, a second `<img>` of the same
    /// file). Past it the cache is emptied rather than tracked file by file.
    static let maxCachedBytes = 64 * 1_048_576

    enum ReadFailure: Error, Equatable {
        case notFound
        case tooLarge
        case failed
    }

    let session: UUID
    let scope: HTMLFileScope
    private let reader: any FileReading
    private var cache: [String: Data] = [:]
    private var cachedBytes = 0
    /// Tasks WebKit has not stopped. A task answered after `stop` raises an exception.
    private var running = Set<ObjectIdentifier>()

    init(session: UUID, scope: HTMLFileScope, reader: any FileReading) {
        self.session = session
        self.scope = scope
        self.reader = reader
    }

    /// Bytes already read, so the page the viewer opened is not fetched a second time.
    func seed(path: String, data: Data) {
        store(data, for: HTMLFileScope.normalize(path))
    }

    var host: String { session.uuidString.lowercased() }

    func url(for path: String) -> URL {
        Self.url(session: session, path: path)
    }

    static func url(session: UUID, path: String) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = session.uuidString.lowercased()
        c.path = HTMLFileScope.normalize(path)
        return c.url ?? URL(string: "about:blank")!
    }

    /// The Mac path `url` asks for, or nil when it is not this session's or leaves the scope. A
    /// folder (`…/docs/`) means its `index.html`, as a server would answer.
    func path(for url: URL) -> String? {
        guard url.scheme == Self.scheme, url.host?.lowercased() == host,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var path = c.path
        if path.isEmpty || path.hasSuffix("/") { path += "index.html" }
        return scope.file(for: path)
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        running.insert(id)
        guard let url = urlSchemeTask.request.url else { return finish(urlSchemeTask, id: id, .failure(.notFound), url: nil) }
        guard let path = path(for: url) else { return finish(urlSchemeTask, id: id, .failure(.notFound), url: url) }
        if let hit = cache[path] { return finish(urlSchemeTask, id: id, .success(hit), url: url, path: path) }
        Task { @MainActor in
            let result = await self.read(path)
            if case .success(let data) = result { self.store(data, for: path) }
            self.finish(urlSchemeTask, id: id, result, url: url, path: path)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        running.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func finish(_ task: any WKURLSchemeTask, id: ObjectIdentifier, _ result: Result<Data, ReadFailure>,
                        url: URL?, path: String? = nil) {
        guard running.remove(id) != nil else { return }
        guard let url else { return task.didFailWithError(URLError(.badURL)) }
        let response: HTTPURLResponse?
        let body: Data
        switch result {
        case .success(let data):
            body = data
            response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": Self.contentType(path ?? url.path),
                "Content-Length": String(data.count),
                "Cache-Control": "no-store",
            ])
        case .failure(let failure):
            body = Data()
            response = HTTPURLResponse(url: url, statusCode: failure == .notFound ? 404 : 500, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "0"])
        }
        guard let response else { return task.didFailWithError(URLError(.cannotParseResponse)) }
        task.didReceive(response)
        if !body.isEmpty { task.didReceive(body) }
        task.didFinish()
    }

    private func store(_ data: Data, for path: String) {
        guard data.count <= Self.maxCachedBytes else { return }
        if cachedBytes + data.count > Self.maxCachedBytes { cache.removeAll(); cachedBytes = 0 }
        cachedBytes += data.count - (cache[path]?.count ?? 0)
        cache[path] = data
    }

    /// The whole file, `FileLimits.maxChunk` at a time.
    func read(_ path: String) async -> Result<Data, ReadFailure> {
        var bytes = Data()
        while true {
            let offset = Int64(bytes.count)
            let result: Result<WireFileChunk, FleetRequestError> = await withCheckedContinuation { continuation in
                reader.readFile(session: session, path: path, offset: offset, limit: FileLimits.maxChunk, maxPixel: nil) {
                    continuation.resume(returning: $0)
                }
            }
            switch result {
            case .failure(.server("not_found")): return .failure(.notFound)
            case .failure: return .failure(.failed)
            case .success(let chunk):
                guard chunk.offset == offset else { return .failure(.failed) }
                if chunk.size > Self.maxFileBytes { return .failure(.tooLarge) }
                bytes.append(chunk.data)
                if chunk.isLast { return .success(bytes) }
                // A reply that adds nothing and is not the end would loop forever.
                if chunk.data.isEmpty { return .failure(.failed) }
            }
        }
    }

    /// What a file is served as. Text types say UTF-8, which is what agents and build tools
    /// write; left unsaid, WebKit reads an HTML file with no `<meta charset>` as Latin-1.
    static func contentType(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        let type: String = switch ext {
        case "html", "htm": "text/html"
        case "xhtml": "application/xhtml+xml"
        case "css": "text/css"
        case "js", "mjs", "cjs": "text/javascript"
        case "json", "map": "application/json"
        case "xml": "application/xml"
        case "svg": "image/svg+xml"
        case "txt", "md", "csv", "log": "text/plain"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "avif": "image/avif"
        case "ico": "image/x-icon"
        case "bmp": "image/bmp"
        case "heic": "image/heic"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "wasm": "application/wasm"
        case "pdf": "application/pdf"
        case "mp4", "m4v": "video/mp4"
        case "webm": "video/webm"
        case "mov": "video/quicktime"
        case "mp3": "audio/mpeg"
        case "m4a": "audio/mp4"
        case "wav": "audio/wav"
        case "ogg": "audio/ogg"
        default: "application/octet-stream"
        }
        let text = type.hasPrefix("text/") || ["application/json", "application/xml", "application/xhtml+xml", "image/svg+xml"].contains(type)
        return text ? type + "; charset=utf-8" : type
    }
}

/// Where a navigation from the page goes.
enum HTMLFileNavigation: Equatable {
    /// Load it in the web view: the page's own files, its frames, `about:`.
    case allow
    /// A file on the Mac the native viewer draws better (markdown, source, an image).
    case openFile(String)
    /// The system's: a web address, `mailto:`, `tel:`.
    case openExternally(URL)
    case cancel

    /// The decision for `url`. `mainFrame` nil is a new window (`target="_blank"`), which the page
    /// itself, never a second window, follows.
    @MainActor static func decide(_ url: URL?, mainFrame: Bool?, handler: HTMLFileSchemeHandler) -> HTMLFileNavigation {
        guard let url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if scheme == "about" || scheme == "data" || scheme == "blob" { return mainFrame == nil ? .cancel : .allow }
        if scheme == HTMLFileSchemeHandler.scheme {
            guard let path = handler.path(for: url) else { return .cancel }
            if mainFrame != false, let kind = LocalFileLink.kind(of: path), kind != .html { return .openFile(path) }
            return .allow
        }
        // A frame may embed the web (a video, a map); a page leaves for it only in Safari.
        if mainFrame == false, scheme == "http" || scheme == "https" { return .allow }
        return .openExternally(url)
    }
}

/// An HTML file from the Mac, live: its scripts run, its styles and images load, its links to
/// sibling pages navigate in place (swipe back to return), and its links to other files open
/// in the file viewer. Web addresses it loads from (a CDN script, a font) load as they would
/// on the Mac; a link that leaves for one opens in Safari.
struct HTMLFileView: View {
    let url: URL
    let handler: HTMLFileSchemeHandler
    @Binding var title: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        HTMLFileWebView(url: url, handler: handler, title: $title) { destination in
            switch destination {
            case .openFile(let path): openURL(URL(fileURLWithPath: path))
            case .openExternally(let url): openURL(url)
            case .allow, .cancel: break
            }
        }
    }
}

struct HTMLFileWebView: UIViewRepresentable {
    let url: URL
    let handler: HTMLFileSchemeHandler
    @Binding var title: String?
    let open: (HTMLFileNavigation) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(handler: handler) }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.open = open
        context.coordinator.title = $title
        let web = Self.make(handler: handler, coordinator: context.coordinator)
        web.load(URLRequest(url: url))
        return web
    }

    /// The view as the screen has it, apart from SwiftUI, so a test loads a page the same way.
    static func make(handler: HTMLFileSchemeHandler, coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Nothing the page stores outlives the screen.
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(handler, forURLScheme: HTMLFileSchemeHandler.scheme)
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = coordinator
        web.uiDelegate = coordinator
        web.allowsBackForwardNavigationGestures = true
        coordinator.observe(web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.open = open
        context.coordinator.title = $title
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.stopLoading()
        coordinator.titleObservation = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let handler: HTMLFileSchemeHandler
        var open: (HTMLFileNavigation) -> Void = { _ in }
        var title: Binding<String?>?
        var titleObservation: NSKeyValueObservation?

        init(handler: HTMLFileSchemeHandler) { self.handler = handler }

        func observe(_ web: WKWebView) {
            titleObservation = web.observe(\.title, options: [.new]) { [weak self] web, _ in
                let value = web.title.flatMap { $0.isEmpty ? nil : $0 }
                Task { @MainActor in self?.title?.wrappedValue = value }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let decision = HTMLFileNavigation.decide(action.request.url, mainFrame: action.targetFrame?.isMainFrame, handler: handler)
            if decision == .allow { return decisionHandler(.allow) }
            decisionHandler(.cancel)
            // Only what the reader did leaves the page: a script that sets `location` to the
            // web on load does not throw them into Safari.
            if action.navigationType == .linkActivated || action.navigationType == .formSubmitted { open(decision) }
        }

        /// `target="_blank"` and `window.open`: the page's own files open in place, anything
        /// else as a link to it would.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            switch HTMLFileNavigation.decide(action.request.url, mainFrame: nil, handler: handler) {
            case .allow: webView.load(action.request)
            case let other: open(other)
            }
            return nil
        }
    }
}
