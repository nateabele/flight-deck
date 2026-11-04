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
    /// The player's page and script as the export names them by default, and the copy of the page a `--player` export may
    /// also write as `index.html`. `checkpoint.json` records the export's own names (`player.entry`, `player.script`).
    static let playerEntry = "export/player.html"
    static let playerScript = "export/player.js"
    static let playerIndex = "export/index.html"
    static let checkpointFile = "export/checkpoint.json"

    /// The revision carries the canvas player: a player page and the script it runs.
    static func hasPlayer(_ files: [WireVisualFile]?) -> Bool { playerPage(files: files ?? [], checkpoint: nil) != nil }

    /// The player page to open: the entry the export's `checkpoint.json` records (`player.entry`, when it is an `.html` page
    /// under `export/` and it and its `player.script` are files of the revision), else `player.html`, else `index.html`, each only beside `player.js`; nil
    /// when the revision has no player. `checkpoint` is that file's bytes, nil before they are on the phone.
    static func playerPage(files: [WireVisualFile], checkpoint: Data?) -> String? {
        let paths = Set(files.map(\.path))
        let player = (checkpoint.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["player"] as? [String: Any]
        let safe = { (name: Any?) -> String? in
            guard let name = name as? String, !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else { return nil }
            return CompExportPage.exportFolder + name
        }
        if let entry = safe(player?["entry"]), entry.lowercased().hasSuffix(".html"), let script = safe(player?["script"]),
           paths.contains(entry), paths.contains(script) { return entry }
        guard paths.contains(playerScript) else { return nil }
        return [playerEntry, playerIndex].first(where: paths.contains)
    }
    private static let exportFolder = "export/"

    /// The bytes of the revision's `checkpoint.json` in `cache`, when they are there with the hash the revision lists.
    static func checkpoint(files: [WireVisualFile], visualID: String, revision: Int, cache: VisualCache?) -> Data? {
        guard let cache, let file = files.first(where: { $0.path == checkpointFile }) else { return nil }
        return cache.data(for: VisualKey(visualID: visualID, revision: revision, path: file.path), sha256: file.sha256)
    }

    /// The player `page` at `state` and `size`: `<page>?size=<size>#<state>`, the defaults when either is unset. The player
    /// shows its entry screen and default viewport for a name it does not know, so a stale state still opens the comp.
    static func playerURL(visualID: String, revision: Int, page: String, state: String?, size: String?, states: [String], sizes: [String]) -> URL {
        VisualSchemeHandler.url(visualID: visualID, revision: revision, path: page, fragment: state ?? states.first,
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
