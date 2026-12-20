import FleetKit
import QuickLookUI
import SwiftUI
import WebKit

/// A bookmarked document in the detail column, over the session it leaves running.
struct BookmarkReader: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BookmarkService
    let id: UUID
    let close: () -> Void
    @State private var file: String?
    @State private var failure: String?
    @State private var margins: DocumentMargins
    @State private var showsMargins = false
    @StateObject private var find = DocumentFind()

    init(store: SessionStore, service: BookmarkService, id: UUID, close: @escaping () -> Void) {
        self.store = store
        self.service = service
        self.id = id
        self.close = close
        _margins = State(initialValue: store.preferences?.preferences.documentMargins ?? DocumentMargins())
    }

    var body: some View {
        if let row = service.rows.first(where: { $0.id == id }) {
            let shown = file ?? row.files.first
            let location = service.location(of: id, file: shown)
            VStack(spacing: 0) {
                header(row, shown: shown, location: location)
                Divider()
                if let location, location.isSavedCopy {
                    Label("The original file is gone. This is the copy Flight Deck saved.", systemImage: "doc.on.doc")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .background(.quaternary.opacity(0.5))
                }
                if let location {
                    BookmarkDocument(location: location, margins: margins, find: find).id(location.url)
                } else {
                    ContentUnavailableView("This file is gone", systemImage: "doc.questionmark",
                                           description: Text("It was deleted before Flight Deck could save a copy."))
                }
            }
            .onAppear { service.perform(.opened, on: id) }
            // For ⌘O (`ToolRunner.aimed`).
            .onChange(of: location?.url, initial: true) { _, url in store.shownDocument = url }
            .onDisappear { if store.shownDocument == location?.url { store.shownDocument = nil } }
            .alert("Couldn’t open the session", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") {}
            } message: { Text(failure ?? "") }
        }
    }

    private func header(_ row: WireBookmark, shown: String?, location: BookmarkService.Location?) -> some View {
        HStack(spacing: 10) {
            Button(action: close) { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless)
                // Not while the find bar is open: there Esc closes the bar, not the document.
                .keyboardShortcut(find.isVisible ? nil : .cancelAction)
                .help("Back (Esc)")
                .accessibilityLabel("Back")
                .accessibilityIdentifier("bookmark-back")
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title).font(.headline).lineLimit(1)
                Text(([row.projectName, row.producedAt.formatted(.relative(presentation: .named))]
                      + (row.sessionTitle.isEmpty ? [] : ["from \(row.sessionTitle)"])).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .help(location?.url.path ?? "")
            Spacer()
            if row.files.count > 1 {
                Picker("Format", selection: Binding(get: { shown ?? "" }, set: { file = $0 })) {
                    ForEach(row.files, id: \.self) { Text(($0 as NSString).pathExtension.uppercased()).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if let location, BookmarkDocument.isMarkdown(location.url) {
                Button("Margins") { showsMargins.toggle() }
                    .accessibilityIdentifier("document-margins")
                    .popover(isPresented: $showsMargins, arrowEdge: .bottom) {
                        DocumentMarginsControl(margins: $margins) { store.preferences?.preferences.documentMargins = margins }
                    }
            }
            // One added from a plain shell came from no session.
            if !row.conversationID.isEmpty {
                Button("Go to Session") { goToSession(row) }
                    .accessibilityIdentifier("bookmark-session")
            }
            if let url = location?.url {
                if let application = DefaultBrowser.opener(for: url) {
                    Button("Open in \(DefaultBrowser.name(of: application))") { DefaultBrowser.open(url) }
                } else {
                    Button("Show in Finder") { DefaultBrowser.open(url) }
                }
            }
            Button { service.perform(row.isKept ? .unkeep : .keep, on: id) } label: {
                Image(systemName: row.isKept ? "pin.fill" : "pin")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(row.isKept ? Color.accentColor : .secondary)
            .help(row.isKept ? "Stop keeping" : "Keep: never falls off")
            .accessibilityLabel(row.isKept ? "Stop keeping" : "Keep")
            Button {
                service.perform(.remove, on: id)
                // The list, because that is where Undo is.
                NotificationCenter.default.post(name: .flightDeckShowBookmarks, object: nil)
            } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove bookmark (the file stays)")
                .accessibilityLabel("Remove bookmark")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func goToSession(_ row: WireBookmark) {
        guard let fleet = FleetService.current else { return }
        switch fleet.openConversation(conversationID: row.conversationID, projectPath: row.projectPath, selecting: true) {
        // `selectedSessionID` clears the document on every assignment, this one included.
        case .success(let session): store.selectSession(session)
        case .failure: failure = "The conversation that made this document could not be reopened."
        }
    }
}

/// The document itself: pages and Markdown in a web view, everything else in Quick Look.
struct BookmarkDocument: View {
    let location: BookmarkService.Location
    let margins: DocumentMargins
    /// ⌘F. Owned by the caller so it outlives a switch of format, and so the caller can tell
    /// whether Esc belongs to the bar.
    @ObservedObject var find: DocumentFind

    static func isMarkdown(_ url: URL) -> Bool { ["md", "mdx", "markdown"].contains(url.pathExtension.lowercased()) }

    var body: some View {
        if Self.isMarkdown(location.url) || ["html", "htm"].contains(location.url.pathExtension.lowercased()) {
            VStack(spacing: 0) {
                if find.isVisible {
                    DocumentFindBar(find: find)
                    Divider()
                }
                BookmarkWebView(location: location, margins: margins, find: find)
            }
        } else {
            BookmarkQuickLook(url: location.url)
        }
    }
}

private struct BookmarkQuickLook: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.previewItem = url as NSURL
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {}
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

struct BookmarkWebView: NSViewRepresentable {
    let location: BookmarkService.Location
    /// For Markdown only: an HTML page is drawn as it was made.
    var margins = DocumentMargins()
    var find: DocumentFind?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsMagnification = true
        find?.attach(web)
        context.coordinator.find = find
        if ["html", "htm"].contains(location.url.pathExtension.lowercased()) {
            web.loadFileURL(location.url, allowingReadAccessTo: location.scope)
        } else {
            // Drawn behind the page, so a dark window does not flash white first.
            web.setValue(false, forKey: "drawsBackground")
            web.configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            context.coordinator.margins = margins
            context.coordinator.load(markdown: location, in: web)
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) { context.coordinator.set(margins, in: web) }

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        web.stopLoading()
        coordinator.find?.detach(web)
        if let page = coordinator.page { try? FileManager.default.removeItem(at: page) }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var page: URL?
        weak var find: DocumentFind?
        /// nil for an HTML page.
        var margins: DocumentMargins?

        /// Restyled in place, so a drag of the slider moves the text without losing the reader's
        /// place. The page itself still runs no script; this is the app's own.
        func set(_ next: DocumentMargins, in web: WKWebView) {
            guard let margins, next != margins else { return }
            self.margins = next
            apply(in: web)
        }

        private func apply(in web: WKWebView) {
            guard let margins else { return }
            web.evaluateJavaScript("document.documentElement.style.setProperty('--margin', '\(margins.css)')")
        }

        /// A change made while the page was loading missed it.
        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) { apply(in: web) }

        /// Rendered to a file rather than loaded as a string: WebKit gives a string page no access
        /// to local images, whatever its base URL. The page runs no script (its own policy says
        /// so), so reading from `/` lets an image load and nothing else.
        func load(markdown location: BookmarkService.Location, in web: WKWebView) {
            let source = location.url, margins = margins ?? DocumentMargins()
            Task {
                let page = await Task.detached(priority: .userInitiated) { () -> URL? in
                    guard let data = try? Data(contentsOf: source) else { return nil }
                    let html = BookmarkMarkdown.page(String(decoding: data, as: UTF8.self), folder: source.deletingLastPathComponent(), margins: margins)
                    let page = FileManager.default.temporaryDirectory.appendingPathComponent("bookmark-\(UUID().uuidString).html")
                    return (try? html.write(to: page, atomically: true, encoding: .utf8)).map { page }
                }.value
                guard let page else { return }
                self.page = page
                web.loadFileURL(page, allowingReadAccessTo: URL(fileURLWithPath: "/"))
            }
        }

        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return decisionHandler(.allow) }
            // A link within the page, or to a sibling page of an HTML document, stays here.
            let here = web.url
            if url.isFileURL, url.path == here?.path { return decisionHandler(.allow) }
            if url.isFileURL, page == nil, ["html", "htm"].contains(url.pathExtension.lowercased()) { return decisionHandler(.allow) }
            decisionHandler(.cancel)
            open(url)
        }

        /// `target="_blank"`: never a second window of ours.
        func webView(_ web: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url { open(url) }
            return nil
        }

        private func open(_ url: URL) {
            if url.isFileURL { DefaultBrowser.open(url) }
            else if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        }
    }
}
