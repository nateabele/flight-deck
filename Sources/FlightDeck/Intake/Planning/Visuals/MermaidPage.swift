import FleetKit
import Foundation
import IntakeKit

/// The page that draws one Mermaid revision (provider `fd.diagram.mermaid`), served by
/// `VisualSchemeHandler` at `fdvisual://<id>/r<n>/`. The page itself is `MermaidPageShell` in
/// FleetKit, which the phone serves too; this names the Mac's URLs and widths for it. The vendored
/// library and its per-load hash check are `MermaidLibrary`, beside it.
enum MermaidPage {
    static let bootstrapName = MermaidPageShell.bootstrapName
    static let bootstrap = MermaidPageShell.bootstrap

    static func html(id: VisualID, source: String?, state: String?, size: String?, error: String? = nil) -> String {
        // The width the size names: a live, fitted page lays the drawing out no wider, so the
        // size switch changes the drawing, not just the label (final review B-I2).
        MermaidPageShell.html(source: source, state: state, size: size, width: size.map(VisualSize.width), error: error,
                              libraryURL: VisualScheme.url(.library(id, name: MermaidLibrary.fileName)).absoluteString,
                              bootstrapURL: VisualScheme.url(.library(id, name: bootstrapName)).absoluteString)
    }
}

/// The page that shows a picture a provider wrote (`fd.diagram.svg`, or any `svg` or `png`
/// entry): the revision's own file as an `<img>`, so script inside an SVG never runs, centred on
/// white paper like a diagram. Served by `VisualSchemeHandler` at `fdvisual://<id>/r<n>/`.
enum ImagePage {
    static let bootstrapName = "fd-image.js"

    static func html(id: VisualID, r: Int, entry: String) -> String {
        let src = VisualScheme.url(.file(id, r: r, path: entry)).absoluteString
        let boot = VisualScheme.url(.library(id, name: bootstrapName)).absoluteString
        let attribute = src.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src fdvisual:; style-src 'unsafe-inline'; img-src fdvisual:">
        <style>
        html, body { margin: 0; padding: 0; background: #ffffff; color: #1d1d1f; }
        body { font: 13px -apple-system, system-ui, sans-serif; overflow: hidden; display: flow-root; }
        #out { display: flex; justify-content: center; padding: 16px; }
        #out img { max-width: 100%; height: auto; }
        .fd-fit #out { box-sizing: border-box; height: 100vh; align-items: center; }
        .fd-fit #out img { max-height: calc(100vh - 32px); }
        </style></head>
        <body><div id="out"><img id="fd-image" alt="" src="\(attribute)"></div>
        <script src="\(boot)"></script>
        </body></html>
        """
    }

    /// Posts what `MermaidPage.bootstrap` posts, once the picture has loaded or failed.
    static let bootstrap = """
    (function () {
      function post(m) { try { window.webkit.messageHandlers.fdvisual.postMessage(m); } catch (e) {} }
      var img = document.getElementById('fd-image');
      function done() {
        var box = img.getBoundingClientRect();
        post({ status: 'rendered', width: Math.ceil(box.width), height: Math.ceil(document.body.getBoundingClientRect().height),
               aspect: box.height > 0 ? box.width / box.height : 0 });
      }
      function failed() { post({ status: 'error', message: 'The picture could not be shown.', height: 0 }); }
      if (img.complete && img.naturalWidth > 0) { done(); } else { img.addEventListener('load', done); img.addEventListener('error', failed); }
    })();
    """
}
