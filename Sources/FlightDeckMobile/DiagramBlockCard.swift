import FleetKit
import SwiftUI
import UIKit
import WebKit

/// How a drawn page went, read back from it once Mermaid has drawn or failed.
struct DiagramDrawing: Equatable {
    /// The drawing's width over its height (its SVG's viewBox); nil when unknown.
    var aspect: Double?
    /// The drawing's own height in points (the viewBox's): the card is never taller, so a small
    /// diagram is not blown up to fill it.
    var naturalHeight: Double?
    /// Mermaid's message when it could not draw.
    var error: String?

    static let script = """
    (function () {
      var fd = document.body ? (document.body.dataset.fd || '') : '';
      if (fd === 'error') { var t = document.getElementById('err-text'); return JSON.stringify({ error: t ? t.textContent : 'The diagram could not be drawn.' }); }
      var s = document.querySelector('#out svg');
      var v = s && s.viewBox && s.viewBox.baseVal;
      return JSON.stringify({ aspect: v && v.height > 0 ? v.width / v.height : 0, height: v ? v.height : 0 });
    })()
    """

    static func parse(_ json: String?) -> DiagramDrawing {
        guard let data = json?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return DiagramDrawing() }
        if let error = object["error"] as? String { return DiagramDrawing(error: error) }
        let aspect = (object["aspect"] as? NSNumber)?.doubleValue ?? 0
        let height = (object["height"] as? NSNumber)?.doubleValue ?? 0
        return DiagramDrawing(aspect: aspect > 0 ? aspect : nil, naturalHeight: height > 0 ? height : nil)
    }
}

/// A plan's inline diagram as a live page: `VisualWebView`'s web view (its non-persistent store,
/// content rules, lockdown script and navigation policy), served by `VisualSchemeHandler`'s inline
/// mode. `interactive` is the viewer, which pinches and pans; the card's is not.
struct DiagramWebView: UIViewRepresentable {
    let source: String
    let rules: WKContentRuleList
    var interactive = false
    var onDrawn: (DiagramDrawing) -> Void = { _ in }

    @MainActor final class Coordinator {
        let inner = VisualWebView.Coordinator()
        var handler: VisualSchemeHandler?
        var source = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let handler = VisualSchemeHandler(inlineDiagram: source)
        context.coordinator.handler = handler
        context.coordinator.source = source
        let web = VisualWebView.make(handler: handler, rules: rules, interactive: interactive, coordinator: context.coordinator.inner)
        wire(web, context.coordinator)
        web.load(URLRequest(url: VisualSchemeHandler.inlinePage))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        wire(web, context.coordinator)
    }

    private func wire(_ web: WKWebView, _ coordinator: Coordinator) {
        coordinator.inner.waitsForDrawing = true
        coordinator.inner.shown = VisualSchemeHandler.inlinePage
        let onDrawn = onDrawn
        coordinator.inner.onLoad = { [weak web] in
            Task { @MainActor in
                let json = try? await web?.evaluateJavaScript(DiagramDrawing.script) as? String
                onDrawn(DiagramDrawing.parse(json))
            }
        }
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.stopLoading()
        coordinator.inner.onLoad = nil
    }
}

/// The content rules every diagram page loads under, compiled once for the app.
@MainActor
enum DiagramRules {
    private static var compiled: WKContentRuleList?

    static func get() async -> WKContentRuleList? {
        if let compiled { return compiled }
        let rules = await VisualWebConfig.compileRules()
        compiled = rules
        return rules
    }
}

/// The plan reader's card for an inline diagram (`PlanDiagram`): the shared chrome, the live page
/// sized to the drawing's shape, and a tap that opens the full-screen viewer.
struct DiagramBlockCard: View {
    let diagram: PlanDiagram
    @StateObject private var model: DiagramCardModel
    @State private var rules: WKContentRuleList?
    @State private var drawing = DiagramDrawing()
    @State private var viewing = false

    /// The picture's height on the card: the drawing's shape at the card's width, within these.
    static let minHeight: CGFloat = 120
    static let maxHeight: CGFloat = 440

    init(diagram: PlanDiagram) {
        self.diagram = diagram
        _model = StateObject(wrappedValue: DiagramCardModel(diagram: diagram))
    }

    /// The drawing's shape at `width`, never taller than the drawing itself (plus the page's
    /// margin), within the card's floor and cap.
    static func pictureHeight(width: CGFloat, aspect: Double?, natural: Double? = nil) -> CGFloat {
        guard let aspect, aspect > 0, width > 0 else { return 200 }
        var height = width / CGFloat(aspect)
        if let natural, natural > 0 { height = min(height, CGFloat(natural) + 32) }
        return min(max(height, minHeight), maxHeight)
    }

    var body: some View {
        DiagramCardView(model: model, onExpand: model.phase == .drawn ? { viewing = true } : nil, compact: true) {
            GeometryReader { geo in
                ZStack {
                    if let rules {
                        DiagramWebView(source: diagram.drawable, rules: rules) { drawing in
                            if let error = drawing.error { model.phase = .failed(error) } else {
                                self.drawing = drawing
                                model.phase = .drawn
                            }
                        }
                    }
                    if model.phase == .drawing { ProgressView() }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .frame(height: Self.pictureHeight(width: max(UIScreen.main.bounds.width - 64, 200), aspect: drawing.aspect,
                                              natural: drawing.naturalHeight))
            .contentShape(Rectangle())
            .onTapGesture { if model.phase == .drawn { viewing = true } }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(diagram.title). Opens full screen.")
        }
        .task { rules = await DiagramRules.get() }
        .fullScreenCover(isPresented: $viewing) {
            DiagramViewerScreen(diagram: diagram, rules: rules)
        }
    }
}

/// An inline diagram full screen: pinch to zoom and drag to pan on the live page, Source for the
/// fence's text, and the plan view's landscape rotation, which a wide diagram needs.
struct DiagramViewerScreen: View {
    let diagram: PlanDiagram
    let rules: WKContentRuleList?
    @Environment(\.dismiss) private var dismiss
    @State private var showSource = false

    var body: some View {
        NavigationStack {
            Group {
                if showSource {
                    ScrollView {
                        Text(diagram.source.trimmingCharacters(in: .newlines))
                            .font(.system(.footnote, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                            .textSelection(.enabled)
                    }
                } else if let rules {
                    DiagramWebView(source: diagram.drawable, rules: rules, interactive: true)
                        .background(Color.white)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(diagram.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(showSource ? "Diagram" : "Source") { showSource.toggle() }
                }
            }
        }
        .allowsLandscape()
    }
}
