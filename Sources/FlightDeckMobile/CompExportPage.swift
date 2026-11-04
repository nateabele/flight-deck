import FleetKit
import SwiftUI

// A canvas comp on the phone (spec §8, §10 `comps`, P2b). Its revision holds the canvas's static export: one page per state
// and size, `export/<screen>@<viewport>.html`, beside the pinned kit stylesheet. The viewer opens the page of the chosen state
// and size live, from the hash-checked cache through `fdvisual:`, never a snapshot. The pages carry no script today; when the
// canvas session adds a read-only player script to `export-checkpoint`, it runs under the viewer's existing policy.
enum CompExportPage {
    static let refFile = "canvas.ref.json"

    /// A revision the canvas made: its files include the canvas reference.
    static func isComp(_ files: [WireVisualFile]?) -> Bool { files?.contains { $0.path == refFile } == true }

    /// The `comps` gate: only a Mac that says it stores comps gets its comp pages opened by state and size.
    static func allowed(detail: WireIntakeDetail?) -> Bool { detail?.comps == true }

    /// The page for `state` at `size`, falling back to the defaults (the first of each, which is how the Mac lists them),
    /// then to any page of the export; nil when the export has no page.
    static func entryPath(files: [WireVisualFile], state: String?, size: String?, states: [String], sizes: [String]) -> String? {
        let pages = Set(files.map(\.path).filter { $0.hasPrefix("export/") && $0.hasSuffix(".html") && !$0.dropFirst(7).contains("/") })
        let s = state ?? states.first, z = size ?? sizes.first
        for candidate in [(s, z), (s, sizes.first), (states.first, z), (states.first, sizes.first)] {
            if let a = candidate.0, let b = candidate.1, pages.contains("export/\(a)@\(b).html") { return "export/\(a)@\(b).html" }
        }
        return pages.sorted().first
    }
}

extension EnvironmentValues {
    /// The plan's Mac said `comps == true`: set by the plan reader, read by the full-screen viewer.
    @Entry var visualComps: Bool = false
}
