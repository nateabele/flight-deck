import FleetKit
import Foundation

/// The wave map's mockup plan, three waves of a per-project font size, shared by the model's
/// tests and the render harness so what is drawn is what is tested.
///
///     wave 1   Migrate the global font size · Settings window (fd-12, existing)
///     wave 2   Font size at surface init (edit, drifted) · Store font size per project ·
///              Font size menu items · Reset font size command
///     wave 3   Apply the project's font size to new tabs · Document the setting
enum WaveMapFixture {
    static let migrate = "new:migrate", settings = "fd-12", surface = "fd-7", store = "new:store"
    static let menu = "new:menu", reset = "new:reset", apply = "new:apply", document = "new:doc"

    static func task(_ op: Int, _ id: String, _ title: String, wave: Int, status: String, origin: String = "new",
                     priority: Int = 2, type: String = "task", description: String? = nil,
                     dependsOn: [String] = [], neededBy: [String] = [], drift: WireTaskDrift? = nil,
                     dropped: Bool = false, also: Int = 0, edited: Bool = false) -> WireReviewTask {
        WireReviewTask(op: op, id: id, title: title, origin: origin, type: type, priority: priority,
                       description: description, isDropped: dropped, undoOp: dropped ? op : nil, alsoDrops: also,
                       drift: drift, reviewEdited: edited,
                       shownID: id.hasPrefix("new:") ? nil : id, wave: wave,
                       dependsOnIDs: dependsOn, neededByIDs: neededBy, status: status)
    }

    static let tasks: [WireReviewTask] = [
        task(0, migrate, "Migrate the global font size", wave: 0, status: "ready", priority: 1,
             description: "Move the one global font size into the new settings schema, so per-project values have somewhere to fall back to.",
             neededBy: [surface, store, reset], also: 3),
        task(1, surface, "Font size at surface init", wave: 1, status: "blocked", origin: "edit",
             description: "Read the font size when a terminal surface is created instead of once at launch.",
             dependsOn: [migrate], neededBy: [apply],
             drift: WireTaskDrift(kind: "drifted", reason: "fd-7 was open at triage and is in_progress by BlueFalcon now",
                                  confirmed: true)),
        task(2, store, "Store font size per project", wave: 1, status: "blocked", priority: 1,
             description: "Persist the terminal font size in the project's settings file, keyed by project root, falling back to the global value.",
             dependsOn: [migrate, settings], neededBy: [apply, document], also: 4),
        task(3, menu, "Font size menu items", wave: 1, status: "blocked",
             description: "Add Bigger, Smaller and Actual Size to the View menu, wired to the per-project setting.",
             dependsOn: [settings], neededBy: [document], edited: true),
        task(4, reset, "Reset font size command", wave: 1, status: "blocked", priority: 3,
             description: "A command-palette entry that clears the project's font size back to the global one.",
             dependsOn: [migrate]),
        task(5, apply, "Apply the project's font size to new tabs", wave: 2, status: "blocked",
             description: "A new tab opened in a project starts at that project's font size.",
             dependsOn: [store, surface]),
        task(6, document, "Document the setting", wave: 2, status: "blocked", priority: 3, type: "docs",
             description: "A short section in the README on per-project font size and the menu items.",
             dependsOn: [store, menu]),
    ]

    static let context = [
        WireContextTask(id: settings, title: "Settings window", shownID: settings, wave: 0, status: "inProgress",
                        neededByIDs: [store, menu]),
    ]

    static let review = WireReleaseReview(
        state: "review", summary: "6 new tasks · 1 edit · 9 dependencies", canRelease: true,
        releaseButton: "Release 6 New Tasks",
        confirmation: "Writes 6 new tasks · 1 edit · 9 dependencies.",
        tasks: tasks, contextTasks: context)

    /// The same plan with the reset command dropped: a struck row in its wave, with Undo.
    static let withDrop: WireReleaseReview = {
        var r = review
        r.droppedLine = "1 dropped"
        r.tasks[4] = task(4, reset, "Reset font size command", wave: 1, status: "blocked", priority: 3, dropped: true)
        r.tasks[0].neededByIDs = [surface, store]
        return r
    }()
}
