import FleetKit
import SwiftUI

// A canvas comp on the phone (spec §8, §10 `comps`, P2b; wave 2 stream E). Its revision holds the canvas's export: one static
// page per state and size, `export/<screen>@<viewport>.html`, beside the pinned kit stylesheet, and, from a canvas that has it,
// the read-only player (`export-checkpoint --player`: `player.html`, `player.js`, `document.json`). The phone runs the player
// when the revision has it, so the comp is interactive: its controls work and a `navigate` control changes the screen. A
// revision without it opens the static page of the chosen state and size. Either way it is live, from the hash-checked cache
// through `fdvisual:`, never a snapshot.
enum CompExportPage {
    static let refFile = "canvas.ref.json"
    /// The player's entry page and script, as the export names them (`checkpoint.json` `player.entry` and `player.script`).
    static let playerEntry = "export/player.html"
    static let playerScript = "export/player.js"

    /// The revision carries the canvas player: its page and the script the page runs.
    static func hasPlayer(_ files: [WireVisualFile]?) -> Bool {
        let paths = Set(files?.map(\.path) ?? [])
        return paths.contains(playerEntry) && paths.contains(playerScript)
    }

    /// The player at `state` and `size`: `player.html?size=<size>#<state>`, the defaults when either is unset. The player
    /// shows its entry screen and default viewport for a name it does not know, so a stale state still opens the comp.
    static func playerURL(visualID: String, revision: Int, state: String?, size: String?, states: [String], sizes: [String]) -> URL {
        VisualSchemeHandler.url(visualID: visualID, revision: revision, path: playerEntry, fragment: state ?? states.first,
                                query: (size ?? sizes.first).map { "size=\($0)" })
    }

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
