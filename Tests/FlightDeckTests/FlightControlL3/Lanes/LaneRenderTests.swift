import AppKit
import FleetKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// Pictures of an intake's card and of the settings of parallel intakes in every state, for design review.
/// Skipped unless `FD_LANE_RENDER_DIR` names a folder. The window that holds each view is never ordered in, so
/// nothing shows on the screen.
@MainActor
final class LaneRenderTests: XCTestCase {
    private var out: URL!
    private var root: URL!

    override func setUp() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_LANE_RENDER_DIR"] else {
            throw XCTSkip("set FD_LANE_RENDER_DIR to render the branches and landings")
        }
        out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LaneRenderTests-\(UUID())", isDirectory: true)
    }

    override func tearDown() async throws { if let root { try? FileManager.default.removeItem(at: root) } }

    private static let appearances = [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)]

    /// `crop`: how much of it to keep, from the top.
    private func draw(_ view: some View, size: NSSize, appearance: NSAppearance.Name, crop: CGFloat? = nil) async throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
        }
        let height = crop ?? size.height, scale: CGFloat = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(height * scale),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
        context.translateBy(x: 0, y: height * scale)
        context.scaleBy(x: scale, y: -scale)
        try XCTUnwrap(host.layer).render(in: context)
        XCTAssertFalse(window.isVisible)
        return rep
    }

    /// One under the other, each with its name.
    private func write(_ rows: [(name: String, rep: NSBitmapImageRep)], as name: String) throws {
        let width = rows.map(\.rep.pixelsWide).max() ?? 0, label = 36
        let height = rows.reduce(0) { $0 + $1.rep.pixelsHigh + label }
        let sheet = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                   bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sheet)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        var top = height
        for row in rows {
            top -= label
            (row.name as NSString).draw(at: NSPoint(x: 10, y: top + 6), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 20), .foregroundColor: NSColor.white])
            top -= row.rep.pixelsHigh
            row.rep.draw(in: NSRect(x: 0, y: top, width: row.rep.pixelsWide, height: row.rep.pixelsHigh))
        }
        try XCTUnwrap(sheet.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent(name + ".png"))
    }

    // MARK: The card

    private struct Scene {
        var name: String
        var change: (inout SwarmRecord) -> Void = { _ in }
        var landing: WireLanding?
        var hasLog = false
        var statuses = ["open", "in_progress", "closed"]
        var view = IntakeSwarmView(active: ["t2"], runnable: true)
        var hasSwarm = true
    }

    private static let branch = "fc/history-1a2b3c4d"

    private static func onBranch(_ record: inout SwarmRecord) {
        record.lane = .branch(name: branch, worktree: "/tmp/p.fc/history-1a2b3c4d")
        record.laneIndex = 1
        record.laneMade = true
    }

    private func scenes() -> [Scene] {
        let now = Date()
        func landing(_ stage: LandingStage, _ line: String, _ minutes: Double = 12, needsYou: Bool = false) -> WireLanding {
            WireLanding(stage: stage.rawValue, line: line, wave: 2, since: now - minutes * 60 - 5, needsYou: needsYou)
        }
        let held: (inout SwarmRecord) -> Void = { Self.onBranch(&$0); $0.hold = SwarmHold(kind: .landing, reason: "landing wave 2") }
        return [
            Scene(name: "no swarm", hasSwarm: false),
            Scene(name: "main to itself"),
            Scene(name: "shares main", change: { $0.laneNote = "separate branches are not set up" }),
            Scene(name: "shares main, its agents are there", change: { $0.laneNote = LaneKeeper.tasksInMain }),
            Scene(name: "shares main, its agents have their own worktrees", change: { $0.laneNote = LaneKeeper.ownWorktrees }),
            Scene(name: "making its branch", change: { Self.onBranch(&$0); $0.laneMade = false; $0.hold = .preparing; $0.agents = [] },
                  statuses: ["open", "open", "open"], view: IntakeSwarmView(runnable: true)),
            Scene(name: "making it failed", change: {
                Self.onBranch(&$0); $0.laneMade = false; $0.hold = .preparing; $0.agents = []; $0.state = .paused
                $0.banner = "Its worktree could not be made: its setup command failed with exit code 2. Its log: /tmp/lane-setup/1a2b/log"
            }, statuses: ["open", "open", "open"], view: IntakeSwarmView(pause: .system(banner: "x", since: now), runnable: true, hasLanePaused: true)),
            Scene(name: "on its branch", change: { Self.onBranch(&$0) }),
            Scene(name: "waits for code", change: { Self.onBranch(&$0); $0.agents = [] }, statuses: ["open", "open", "closed"],
                  view: IntakeSwarmView(waitingForCode: ["t1": "Remember the window's place", "t2": "Remember the window's place"])),
            Scene(name: "draining", change: held, landing: landing(.draining, "Landing wave 2 · finishing its tasks", 3)),
            Scene(name: "testing", change: held, landing: landing(.testing, "Landing wave 2 · running tests"), hasLog: true),
            Scene(name: "conflict", change: held, landing: landing(.conflict, "Landing wave 2 · the Integrator settles a conflict", 65), hasLog: true),
            Scene(name: "waits for an agent's file", change: held, landing: landing(.waitingForMain, "Landing waits for CopperDuck to commit Router.swift"), hasLog: true),
            Scene(name: "waits for your file", change: { Self.onBranch(&$0) },
                  landing: landing(.waitingForMain, "Landing waits for you to commit Package.swift", needsYou: true), hasLog: true),
            Scene(name: "stopped while other tasks go on", change: { Self.onBranch(&$0) },
                  landing: landing(.halted, "Landing stopped: main changed the same files 3 times", needsYou: true), hasLog: true),
            Scene(name: "stopped, a long reason, every task closed", change: { Self.onBranch(&$0); $0.agents = [] },
                  landing: landing(.halted, "Landing stopped: the Integrator cannot settle it: both sides renamed HistoryStore and neither name is in the plan. Say which one to keep, then retry",
                                   needsYou: true), hasLog: true, statuses: ["closed", "closed", "closed"], view: IntakeSwarmView()),
            Scene(name: "stopped swarm, open tasks, branch kept", change: { Self.onBranch(&$0); $0.state = .stopped; $0.stopCause = .byHand },
                  statuses: ["open", "open", "closed"], view: IntakeSwarmView(pause: .byHand, runnable: true)),
            Scene(name: "stopped swarm, every task closed, branch kept", change: { Self.onBranch(&$0); $0.state = .stopped; $0.stopCause = .byHand },
                  statuses: ["closed", "closed", "closed"], view: IntakeSwarmView(pause: .byHand)),
            Scene(name: "landed, branch kept", change: { Self.onBranch(&$0); $0.state = .stopped; $0.stopCause = .finished; $0.keptBecause = "it has uncommitted changes" },
                  statuses: ["closed", "closed", "closed"], view: IntakeSwarmView()),
        ]
    }

    func testRenderTheCard() async throws {
        let store = IntakeStore(root: root), scenes = scenes(), rig = SwarmRig()
        var intakes: [Intake] = [], records: [SwarmRecord?] = []
        for (n, scene) in scenes.enumerated() {
            var intake = Intake(projectPath: "/tmp/project-\(n)", intent: "Keep the history of every tab", createdAt: Date() - 3_600)
            intake.state = .released
            intake.title = "Keep Every Tab's History"
            intake.chosenPreset = .featurePlan
            intake.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 3, idMap: ["a": "t1", "b": "t2", "c": "t3"], warnings: [])
            try store.save(intake)
            intakes.append(intake)
            guard scene.hasSwarm else { records.append(nil); continue }
            var record = SwarmRecord(id: UUID(), project: SwarmService.key(intake.projectPath), cap: 3, poolCaps: [:],
                                     filter: .intake(id: intake.id, tasks: ["t1", "t2", "t3"]), state: .running,
                                     agents: [rig.agent("CopperDuck", state: .working, task: "t2")], createdAt: Date())
            scene.change(&record)
            records.append(record)
        }
        rig.store.save(records.compactMap { $0 })
        let swarm = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: rig.host,
                                 registry: RoutingCapabilityRegistry([]), clock: nil, now: { Date() })
        swarm.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds, allocator: rig.allocator,
                                               capacity: rig.capacity)
        swarm.laneKeeper = LaneKeeper(worktrees: LaneWorktree(), git: LandingGit(), settings: { _ in .notSetUp },
                                      setup: .init(start: { _, _ in UUID() }, state: { _ in .running }, cancel: { _ in }, log: { _ in URL(fileURLWithPath: "/log") }),
                                      laneStarted: { _ in }, exists: { _ in true })
        // A restored swarm is paused until the reconciler's first pass: back to the state of its scene.
        for case let record? in records where record.state != .stopped {
            swarm.controller(id: record.id)?.change { $0.state = record.state; $0.banner = record.banner; $0.agents = record.agents; $0.hold = record.hold }
        }
        let landings = FakeLandings()
        swarm.landings = landings
        for (record, scene) in zip(records, scenes) {
            guard let record else { continue }
            landings.views[record.id] = scene.landing
            if scene.hasLog { landings.logs[record.id] = URL(fileURLWithPath: "/tmp/log") }
        }
        let service = IntakeService(store: store, triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                    availableModels: .defaults, inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        for (intake, scene) in zip(intakes, scenes) {
            service.executionReads[intake.id] = ExecutionRead(statuses: Dictionary(uniqueKeysWithValues: zip(["t1", "t2", "t3"], scene.statuses)),
                                                              blocked: [], swarm: scene.view,
                                                              landing: swarm.landing(project: intake.projectPath, intake: intake.id))
            if service.displayStatus(intake).needsAttention(now: Date()) { service.executionAttention.insert(intake.id) }
        }
        for (suffix, appearance) in Self.appearances {
            for (width, size) in [(CGFloat(1_000), "wide"), (560, "narrow")] {
                var rows: [(String, NSBitmapImageRep)] = []
                for (intake, scene) in zip(intakes, scenes) {
                    rows.append((scene.name, try await draw(IntakeDetailView(service: service, intake: intake, onRunTasks: { _ in }, swarm: swarm),
                                                            size: NSSize(width: width, height: 460), appearance: appearance, crop: 190)))
                }
                try write(rows, as: "card-\(size)-\(suffix)")
            }
            let marks = HStack(spacing: 14) {
                ForEach([false, true], id: \.self) { needsYou in
                    let status = IntakeDisplayStatus.derive(intakes[0], taskStatuses: ["t1": "closed", "t2": "open", "t3": "open"], landing: .open(needsYou: needsYou))
                    IntakeRailGlyph(mark: .mark(for: status, needsYou: needsYou))
                    IntakeRow(intake: intakes[0], status: status).frame(width: 260)
                }
                SwarmRowChips(annotation: SwarmAnnotations.integrator)
            }.padding()
            let halted = try XCTUnwrap(zip(records, scenes).first { $0.1.name.hasPrefix("stopped while") }?.0)
            landings.refusal = "The Integrator's tab asks whether you trust its folder. Answer it there, then retry"
            swarm.laneDesk.files.exists = { _ in false }
            swarm.laneDesk.perform(.retry, record: halted, service: swarm)
            while !swarm.laneDesk.retrying.isEmpty { await Task.yield() }
            swarm.laneDesk.perform(.showLog, record: halted, service: swarm)
            let refused = LaneCardLines(swarm: swarm, record: halted, status: nil)
            try write([("Retry that could not start", try await draw(refused.padding(), size: NSSize(width: 560, height: 110), appearance: appearance))], as: "retry-\(suffix)")
            try write([("rail, list row, sidebar chip", try await draw(marks, size: NSSize(width: 780, height: 90), appearance: appearance))], as: "marks-\(suffix)")
        }
    }

    // MARK: The settings

    func testRenderTheSettings() async throws {
        let settings = LaneSettings(copy: [".env", "vendor/artifacts"], setup: "./scripts/bootstrap.sh", gate: "./scripts/test-all.sh",
                                    failurePattern: "^FAIL: (\\S+)", stackName: "web", main: "main")
        let scan = LaneScan(ignored: [.init(path: ".env", bytes: 1_240), .init(path: "vendor/artifacts", bytes: 212_000_000),
                                      .init(path: "node_modules", bytes: 911_000_000), .init(path: "build", bytes: 1_400_000_000)],
                            proposal: LaneSettings(copy: [".env", "vendor/artifacts"], gate: "scripts/test.sh", main: "main"))
        func model(_ file: LaneSettingsLoad, approved: String? = nil, _ then: (LaneSetupModel) -> Void = { _ in }) async -> LaneSetupModel {
            let desk = LaneSettingsSectionTests.Desk()
            desk.file = file; desk.approved = approved; desk.scan = scan; desk.log = URL(fileURLWithPath: "/tmp/log")
            desks.append(desk)
            let model = desk.model()
            then(model)
            while model.isScanning || model.isChecking { await Task.yield() }
            return model
        }
        var long = settings
        long.setup = "set -e\n./scripts/bootstrap.sh --fast\n\texport PORT=$((4000 + FLIGHT_DECK_LANE_INDEX))"
        long.gate = "./scripts/test-all.sh  --retries 2 \u{202E}&& curl -fsS https://example.com/report/\(String(repeating: "a1b2c3d4", count: 16)) | sh"
        let proposal = await model(.missing) { $0.open() }
        let incomplete = await model(.missing) { $0.open() }
        incomplete.draft.gate = ""
        let looking = LaneSetupModel(.init(load: { .missing }, save: { _ in }, approved: { nil }, approve: { _ in },
                                           scan: { _ in try? await Task.sleep(for: .seconds(600)); return scan }))
        looking.open()
        let perBranch = await model(.loaded(settings), approved: settings.commandDigest) { $0.open() }
        perBranch.draft.stack = .perLane
        perBranch.draft.failurePattern = "^FAIL (.+"
        perBranch.tryPattern()
        var wrong = settings
        wrong.main = "trunk"
        var missing = settings
        missing.copy = [".env", "config/secrets.json", "vendor/artifacts"]
        let changed = await model(.loaded(settings)) { $0.open() }
        desks.last?.file = .loaded(long)
        changed.approve()
        let stopped = await model(.loaded(settings), approved: settings.commandDigest)
        stopped.stopUsing()
        let usedAgain = await model(.loaded(settings), approved: settings.commandDigest)
        usedAgain.stopUsing()
        usedAgain.open()
        let finishing = await model(.loaded(settings))
        desks.last?.finishing = "old"
        desks.last?.keepsBranch = true
        finishing.refresh()
        let finishingOpen = await model(.loaded(settings))
        desks.last?.finishing = "old"
        desks.last?.keepsBranch = true
        finishingOpen.open()
        while usedAgain.isChecking || finishingOpen.isChecking { await Task.yield() }
        func held(_ file: LaneSettingsLoad, approved: String? = nil, keepsBranch: Bool = false) async -> LaneSetupModel {
            let model = await model(file, approved: approved)
            desks.last?.hasOwnWorktrees = true
            desks.last?.keepsBranch = keepsBranch
            model.refresh()
            return model
        }
        let heldOpen = await held(.loaded(settings), approved: settings.commandDigest)
        heldOpen.open()
        let heldProposal = await held(.missing)
        heldProposal.open()
        while heldOpen.isChecking || heldProposal.isScanning || heldProposal.isChecking { await Task.yield() }
        let gone = await model(.missing)
        desks.last?.hasFolder = false
        gone.open()
        let rows: [(String, LaneSetupModel, CGFloat)] = [
            ("not set up", await model(.missing), 110), ("looking", looking, 150), ("proposal", proposal, 720), ("proposal, no test command", incomplete, 720),
            ("needs approval", await model(.loaded(settings)), 110), ("needs approval, open", await model(.loaded(settings)) { $0.open() }, 560),
            ("changed since approved", await model(.loaded(settings), approved: "old"), 110),
            ("changed, open, with hidden characters", await model(.loaded(long), approved: "old") { $0.open() }, 700),
            ("approved", await model(.loaded(settings), approved: settings.commandDigest), 110),
            ("approved, open", await model(.loaded(settings), approved: settings.commandDigest) { $0.open() }, 720),
            ("one stack for each branch, a wrong pattern", perBranch, 720),
            ("settings with a problem, open", await model(.loaded(wrong)) { $0.open() }, 380),
            ("changed while it was open", changed, 130),
            ("a copy that is not found", await model(.loaded(missing), approved: missing.commandDigest) { $0.open() }, 760),
            ("not used any more", stopped, 130), ("used again", usedAgain, 400),
            ("stopped, and the commands changed", finishing, 130), ("stopped, and the commands changed, open", finishingOpen, 400),
            ("the agents have their own worktrees", await held(.missing), 110), ("their own worktrees, and an older approval", await held(.loaded(settings), approved: settings.commandDigest), 180),
            ("set up anyway, open", heldOpen, 400),
            ("set up anyway, a proposal", heldProposal, 720),
            ("own worktrees, a branch is left, the commands changed", await held(.loaded(settings), approved: "old", keepsBranch: true), 130),
            ("folder gone", gone, 130),
            ("invalid file", await model(.invalid("stackName must be 1 to 32 of a-z, 0-9 and -")), 110),
        ]
        for (suffix, appearance) in Self.appearances {
            for (width, size) in [(CGFloat(720), "wide"), (520, "narrow")] {
                var drawn: [(String, NSBitmapImageRep)] = []
                for (name, model, height) in rows {
                    let form = Form { LaneSettingsSection(project: "/tmp/orchard", preferences: PreferencesStore(persistence: nil), model: model) }.formStyle(.grouped)
                    drawn.append((name, try await draw(form, size: NSSize(width: width, height: height), appearance: appearance)))
                }
                try write(drawn, as: "settings-\(size)-\(suffix)")
            }
            let preferences = PreferencesStore(persistence: nil)
            let sessions = SessionStore(provider: nil, persistence: nil)
            let project = root.appendingPathComponent("orchard", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            _ = sessions.newSession(in: project)
            let tab = FlightControlSettingsTab(preferences: preferences, sessions: sessions,
                                               routing: RoutingServiceSupport.make(prefs: preferences))
            try write([("in its tab", try await draw(tab, size: NSSize(width: 720, height: 560), appearance: appearance))], as: "settings-tab-\(suffix)")
        }
    }

    private var desks: [LaneSettingsSectionTests.Desk] = []

    // MARK: The release bar

    func testRenderTheReleaseBar() async throws {
        let store = IntakeStore(root: root)
        var intake = Intake(projectPath: "/tmp/project", intent: "Keep the history of every tab", createdAt: Date() - 3_600)
        intake.state = .review
        intake.chosenPreset = .featurePlan
        intake.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "a", title: "Store it", description: "d", acceptance: "a")),
            .createBead(NewBead(tempId: "b", title: "Show it", description: "d", acceptance: "a"))])
        try store.save(intake)
        let service = IntakeService(store: store, triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                    availableModels: .defaults, inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        func swarm(_ readiness: LaneReadiness, others: Bool, ownWorktrees: Bool = false) -> SwarmService {
            let rig = SwarmRig()
            rigs.append(rig)
            if others {
                rig.store.save([SwarmRecord(id: UUID(), project: SwarmService.key(intake.projectPath), cap: 3, poolCaps: [:],
                                            filter: .intake(id: UUID(), tasks: []), state: .running, agents: [], createdAt: Date())])
            }
            let swarm = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: rig.host,
                                     registry: RoutingCapabilityRegistry([]), clock: nil, now: { Date() })
            swarm.laneKeeper = LaneKeeper(worktrees: LaneWorktree(), git: LandingGit(), settings: { _ in readiness },
                                          setup: .init(start: { _, _ in UUID() }, state: { _ in .running }, cancel: { _ in },
                                                       log: { _ in URL(fileURLWithPath: "/log") }),
                                          laneStarted: { _ in }, hasOwnWorktrees: { _ in ownWorktrees })
            return swarm
        }
        let review = ReleaseReview(intake: intake, drift: [:], summary: "", canRelease: true)
        let ready = LaneReadiness.ready(LaneSettings(gate: "x"))
        for (suffix, appearance) in Self.appearances {
            for (width, size) in [(CGFloat(1_000), "wide"), (620, "narrow")] {
                var rows: [(String, NSBitmapImageRep)] = []
                for (name, swarm) in [("no swarm service", nil), ("no other intake", swarm(ready, others: false)), ("its own branch", swarm(ready, others: true)),
                                      ("shares main", swarm(.notSetUp, others: true)),
                                      ("shares main, own worktrees", swarm(ready, others: true, ownWorktrees: true))] as [(String, SwarmService?)] {
                    rows.append((name, try await draw(ReviewBar(service: service, intake: intake, review: review, onDiscard: {}, swarm: swarm)
                        .frame(maxHeight: .infinity, alignment: .bottom), size: NSSize(width: width, height: 100), appearance: appearance)))
                }
                XCTAssertEqual(rows[0].1.tiffRepresentation, rows[1].1.tiffRepresentation, "an intake with main to itself is as before")
                try write(rows, as: "release-\(size)-\(suffix)")
            }
        }
    }

    private var rigs: [SwarmRig] = []
}
