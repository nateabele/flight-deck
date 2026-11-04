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
