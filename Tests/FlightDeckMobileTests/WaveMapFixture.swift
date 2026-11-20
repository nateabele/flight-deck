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

    /// The same plan released and under way: live statuses and holders, the store task's agent
    /// blocked on a form, and the released bar's progress line.
    static let storeBlocker = WireTaskBlocker(
        key: "store-block", agentName: "PinkPelican",
        summary: "The settings schema has no per-project section yet. Which file should hold it, and may I migrate old values?",
        since: Date().addingTimeInterval(-2 * 3600),
        fields: [WireBlockerField(id: "file", label: "Where the per-project value lives", kind: "choice",
                                  options: [".flightdeck/settings.json", "the project's .editorconfig"]),
                 WireBlockerField(id: "migrate", label: "Migrate existing global values", kind: "check"),
                 WireBlockerField(id: "key", label: "Settings key name", kind: "text")])
    static let released: WireReleaseReview = {
        var r = review
        r.state = "released"
        r.canRelease = false
        r.canSendBack = false
        r.confirmation = ""
        r.result = WireReleaseResult(taskCount: 6)
        r.progress = "Released: 2 ready · 2 in progress · 2 blocked · 1 done"
        let live: [String: (String, String?, String)] = [
            migrate: ("done", nil, "fd-20"), surface: ("inProgress", "BlueFalcon", "fd-7"),
            store: ("inProgress", "PinkPelican", "fd-21"), menu: ("ready", nil, "fd-22"), reset: ("ready", nil, "fd-23"),
            apply: ("blocked", nil, "fd-24"), document: ("blocked", nil, "fd-25"),
        ]
        r.tasks = r.tasks.map { task in
            var t = task
            t.drift = nil
            t.reviewEdited = false
            if let (status, holder, shown) = live[t.id] { t.status = status; t.holder = holder; t.shownID = shown }
            if t.id == store { t.blocker = storeBlocker }
            return t
        }
        return r
    }()

    /// When the ETA fixtures were "received": `etaAt` and the running tasks' elapsed are as of then.
    static let etaNow = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// The plan with estimates and the three-wave spans, for the review's header and wave titles.
    static let reviewWithETA: WireReleaseReview = {
        var r = review
        let estimates = [migrate: 15, surface: 20, store: 40, menu: 25, reset: 10, apply: 30, document: 20]
        r.tasks = r.tasks.map { var t = $0; t.estimateMinutes = estimates[t.id]; return t }
        r.projectETA = WireProjectETA(minutes: 135, floorMinutes: 75, cap: 3, unestimated: 0, waitingOutside: 0)
        r.waveSpans = [WireWaveSpan(wave: 0, minutes: 15), WireWaveSpan(wave: 1, minutes: 40), WireWaveSpan(wave: 2, minutes: 30)]
        return r
    }()

    /// The released plan under way: store (40m estimate) is 52 minutes in and over, surface is
    /// 12 in, migrate took 18; the swarm is in wave 2 of 3 and was re-estimated after wave 1.
    static let releasedWithETA: WireReleaseReview = {
        var r = released
        let estimates = [migrate: 15, surface: 20, store: 40, menu: 25, reset: 10, apply: 30, document: 20]
        r.tasks = r.tasks.map { var t = $0; t.estimateMinutes = estimates[t.id]; return t }
        for i in r.tasks.indices {
            switch r.tasks[i].id {
            case migrate: r.tasks[i].actualMinutes = 18
            case surface: r.tasks[i].elapsedMinutes = 12
            case store: r.tasks[i].elapsedMinutes = 52; r.tasks[i].overrun = true
            default: break
            }
        }
        r.projectETA = WireProjectETA(minutes: 95, floorMinutes: 60, cap: 3, unestimated: 0, waitingOutside: 0,
                                      etaAt: etaNow.addingTimeInterval(95 * 60), paused: false, currentWave: 2, waveCount: 3,
                                      reestimatedAfterWave: 1, reestimating: false)
        r.waveSpans = [WireWaveSpan(wave: 0, minutes: 18), WireWaveSpan(wave: 1, minutes: 55), WireWaveSpan(wave: 2, minutes: 30)]
        return r
    }()

    /// The same plan with the reset command dropped: a struck row in its wave, with Undo.
    static let withDrop: WireReleaseReview = {
        var r = review
        r.droppedLine = "1 dropped"
        r.tasks[4] = task(4, reset, "Reset font size command", wave: 1, status: "blocked", priority: 3, dropped: true)
        r.tasks[0].neededByIDs = [surface, store]
        return r
    }()
}
