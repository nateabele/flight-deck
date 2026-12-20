import AppKit
import SwiftUI
import WebKit

/// ⌘F in a document shown in a web view: the bookmark reader and the guided stage's document.
///
/// **Why our own bar.** `WKWebView` on macOS has no public find interface: it does not answer
/// `performTextFinderAction:` (measured: `responds(to:)` is false, and it is no
/// `NSTextFinderClient`), so the usual `NSTextFinder` bar cannot be put on it. What it does have
/// is `find(_:configuration:)`, which selects the next match and scrolls it into view. The bar
/// is SwiftUI over that call.
///
/// **How ⌘F reaches it.** The Edit menu sends `find:` and its kin to the first responder
/// (`EditCommands`). A focused terminal takes them, as before. Nothing in a document's chain
/// answers them (the web view does not, and the bar's field editor does not), so when the send
/// goes unanswered `EditCommands` hands it to `DocumentFind.route`, which picks the document
/// on the key window. Opening the reader takes the terminal out of the window, so there is no
/// hidden terminal left to swallow the keystroke.
@MainActor
final class DocumentFind: ObservableObject {
    @Published var isVisible = false
    @Published var query = ""
    /// nil until a search has run for the current query.
    @Published private(set) var matches: Int?
    /// Bumped to put the caret in the field: a `@FocusState` cannot be set from here.
    @Published private(set) var focusRequest = 0

    private weak var web: WKWebView?
    private var searchedQuery = ""

    // MARK: Which document the menu means

    private static var live: [Weak] = []
    private struct Weak { weak var find: DocumentFind? }

    /// The document on the key window, the most recently shown one first. nil when no document
    /// is on screen, which leaves ⌘F doing nothing, as it did before there was a bar.
    static func active(in window: NSWindow? = NSApp.keyWindow) -> DocumentFind? {
        live.removeAll { $0.find?.web == nil }
        return live.reversed().compactMap(\.find).first { $0.web?.window != nil && ($0.web?.window === window || window == nil) }
    }

    /// The Edit menu's find actions, for a send no responder took. Returns whether a document
    /// took it.
    @discardableResult
    static func route(_ action: Selector, in window: NSWindow? = NSApp.keyWindow) -> Bool {
        guard let find = active(in: window) else { return false }
        switch action {
        case #selector(Ghostty.SurfaceView.find(_:)): find.show()
        case #selector(Ghostty.SurfaceView.findNext(_:)): find.step(backwards: false)
        case #selector(Ghostty.SurfaceView.findPrevious(_:)): find.step(backwards: true)
        case #selector(Ghostty.SurfaceView.selectionForFind(_:)): find.useSelection()
        case #selector(Ghostty.SurfaceView.findHide(_:)): find.hide()
        default: return false
        }
        return true
    }

    func attach(_ web: WKWebView) {
        self.web = web
        Self.live.removeAll { $0.find === self || $0.find == nil }
        Self.live.append(Weak(find: self))
        // A new page: the old count was of the old one.
        matches = nil
        searchedQuery = ""
    }

    func detach(_ web: WKWebView) {
        guard self.web === web else { return }
        self.web = nil
        isVisible = false
    }

    // MARK: Actions

    func show() {
        isVisible = true
        focusRequest += 1
    }

    func hide() {
        isVisible = false
        guard let web else { return }
        // Back to the page, so the arrow keys scroll it again.
        web.window?.makeFirstResponder(web)
    }

    /// ⌘G with no bar open runs the last query, the way TextEdit and Safari do.
    func step(backwards: Bool) {
        guard !query.isEmpty else { return show() }
        Task { await search(backwards: backwards) }
    }

    /// ⌘E: the page's selection becomes the query, without opening the bar.
    func useSelection() {
        guard let web else { return }
        Task {
            let picked = (try? await web.evaluateJavaScript("window.getSelection().toString()")) as? String ?? ""
            let text = picked.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            query = text
            await count()
        }
    }

    /// A change to the field: from the top, so typing a longer word never skips the match the
    /// shorter one was on.
    func queryChanged() {
        Task { await search(backwards: false, fromTop: true) }
    }

    /// Selects the next (or previous) match and scrolls to it. Returns whether one was found.
    @discardableResult
    func search(backwards: Bool, fromTop: Bool = false) async -> Bool {
        guard let web else { return false }
        let needle = query
        guard !needle.isEmpty else {
            matches = nil
            searchedQuery = ""
            _ = try? await web.evaluateJavaScript("window.getSelection().removeAllRanges()")
            return false
        }
        if fromTop || needle != searchedQuery {
            _ = try? await web.evaluateJavaScript("window.getSelection().removeAllRanges()")
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        let found = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            web.find(needle, configuration: configuration) { done.resume(returning: $0.matchFound) }
        }
        // A later keystroke has already started its own search; its count is the one to show.
        guard needle == query else { return found }
        if needle != searchedQuery { await count() }
        if !found { matches = 0 }
        return found
    }

    /// How many times the query appears in the page's text, case ignored. The page's own
    /// scripts may be off (a Markdown page runs none); this is the app's script, which runs
    /// regardless.
    private func count() async {
        guard let web else { return }
        let needle = query
        let script = """
        (() => {
          const text = (document.body ? document.body.innerText : '').toLowerCase();
          const needle = \(Self.jsString(needle.lowercased()));
          if (!needle) return 0;
          let n = 0, at = text.indexOf(needle);
          while (at !== -1) { n++; at = text.indexOf(needle, at + needle.length); }
          return n;
        })()
        """
        let result = try? await web.evaluateJavaScript(script)
        guard needle == query else { return }
        matches = (result as? NSNumber)?.intValue
        searchedQuery = needle
    }

    /// A JSON string literal is a JavaScript one, quotes and line breaks escaped.
    static func jsString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }
}

/// The bar above the document while a search is open.
struct DocumentFindBar: View {
    @ObservedObject var find: DocumentFind
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in document", text: $find.query)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 280)
                .focused($focused)
                .onSubmit { find.step(backwards: NSEvent.modifierFlags.contains(.shift)) }
                .onExitCommand { find.hide() }
                .onChange(of: find.query) { _, _ in find.queryChanged() }
                .accessibilityIdentifier("document-find-field")
            if let matches = find.matches, !find.query.isEmpty {
                Text(matches == 0 ? "Not found" : matches == 1 ? "1 match" : "\(matches) matches")
                    .font(.callout).monospacedDigit()
                    .foregroundStyle(matches == 0 ? Color.red : .secondary)
                    .accessibilityIdentifier("document-find-count")
            }
            ControlGroup {
                Button { find.step(backwards: true) } label: { Image(systemName: "chevron.left") }
                    .help("Previous (⇧⌘G)")
                    .accessibilityLabel("Previous match")
                Button { find.step(backwards: false) } label: { Image(systemName: "chevron.right") }
                    .help("Next (⌘G)")
                    .accessibilityLabel("Next match")
            }
            .fixedSize()
            .disabled(find.query.isEmpty)
            Spacer()
            Button("Done") { find.hide() }
                .accessibilityIdentifier("document-find-done")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .onAppear { focused = true }
        .onChange(of: find.focusRequest) { _, _ in focused = true }
    }
}
