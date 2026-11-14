import AppKit
import FleetKit
import IntakeKit
import WebKit
import XCTest
@testable import FlightDeck

/// `flightdeck canvas …` run in this process against a real `CanvasControl`, exactly as the socket would: the arguments are
/// parsed by the CLI's own parser, the stream is driven by the CLI's own `CanvasCommandRunner`, and each request reaches
/// the canvas as the caller given (an intake's runner, for comps), with the socket's error mapping.
final class InProcessCanvasCLI: CanvasCLI, @unchecked Sendable {
    let control: CanvasControl
    let caller: ControlCaller
    init(_ control: CanvasControl, caller: ControlCaller) { self.control = control; self.caller = caller }

    func run(_ arguments: [String], stdin: URL?) async throws -> CanvasCLIResult {
        try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                do {
                    guard case .canvas(let command) = try CLIArguments.parse(["canvas"] + arguments).command else { throw CLIUsageError("not canvas") }
                    // `canvas --help` never reaches the app: `CLIRunner` prints the usage itself.
                    if command.operation == "help" { return continuation.resume(returning: CanvasCLIResult(exitCode: 0, stdout: Data(CanvasArguments.help.utf8), stderr: "")) }
                    let input = try stdin.map { try FileHandle(forReadingFrom: $0) }
                    var out: [String] = [], err: [String] = [], cid = 0, requests: [Int: FleetRequest] = [:]
                    var runner: CanvasCommandRunner?
                    let hooks = CanvasRunnerHooks(
                        send: { request in cid += 1; requests[cid] = request; return cid },
                        expect: { [control, caller] id, handler in
                            Task { @MainActor in
                                guard case .canvas(let request)? = requests[id] else { return handler(.err(cid: id, code: "bad", message: nil)) }
                                do { handler(.canvas(cid: id, json: try await control.request(request, caller: caller, scope: .full))) }
                                catch let error as CanvasControlError { handler(.err(cid: id, code: error.code, message: error.message)) }
                                catch { handler(.err(cid: id, code: "canvas_refused", message: String(describing: error))) }
                            }
                        },
                        out: { out.append($0) }, err: { err.append($0) },
                        finish: { code in
                            _ = runner
                            continuation.resume(returning: CanvasCLIResult(exitCode: code, stdout: Data(out.joined(separator: "\n").utf8), stderr: err.joined(separator: "\n")))
                        },
                        schedule: { delay, action in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action) })
                    runner = CanvasCommandRunner(command: command, session: nil, hooks: hooks,
                                                 chunks: CanvasChunkReader(read: { try input?.read(upToCount: CanvasChunkReader.limit) ?? Data() }))
                    runner?.start()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

/// The P2b integration spike (spec §8, items 1–3) and the comp paths built on it, against the REAL canvas engine: a
/// `CanvasControl` with the production renderer and no runtime double, booted offscreen (no window, no tab) the way a
/// detached ThreadRunner reaches it. Runs in the hosted suite on the UI-test Mac.
@MainActor
final class CanvasCompSpikeTests: XCTestCase {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let ndjson = """
    {"id":"r1-home","ops":[{"op":"add","to":"root","id":"home","type":"VStack","props":{"gap":8,"padding":16},"kids":[{"id":"home-title","type":"Text","props":{"text":"Welcome","style":"title"}},{"id":"home-go","type":"Button","props":{"title":"Continue","role":"default"}}]}]}
    {"id":"r1-settings","ops":[{"op":"add","to":"root","id":"settings","type":"VStack","props":{"padding":16},"kids":[{"id":"settings-name","type":"TextField","props":{"placeholder":"Your name","value":"Ada"}}]}]}
    {"id":"r1-declare","ops":[{"op":"set","id":"root","props":{"screens":[{"id":"home","label":"Home"},{"id":"settings","label":"Settings"}],"viewports":[{"id":"phone","profile":"iPhone 15","width":390,"height":844},{"id":"desktop","profile":"macOS-15-v2","width":1000,"height":700}],"defaultScreen":"home","defaultViewport":"phone"}}]}

    """
    let intake = UUID(), project = UUID()
    var root: URL!
    var control: CanvasControl!
    var intakeDir: URL { root.appendingPathComponent("intake", isDirectory: true) }
    var evidence: [String] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("comp-spike-" + UUID().uuidString, isDirectory: true)
        control = CanvasControl(root: root.appendingPathComponent("Canvas"), resources: Self.repo.appendingPathComponent("Resources/Canvas/production"),
                                enabled: { true }, ownerProject: { _ in nil })
        control.intakeProject = { [intake, project] in $0 == intake ? project : nil }
    }
    override func tearDown() async throws {
        print("COMP SPIKE EVIDENCE: " + evidence.joined(separator: " | "))
        CanvasCompHost.engine = nil; CanvasCompHost.onPins = nil; CanvasCompHost.onEdited = nil; CanvasCompHost.enabled = { CanvasPreferences.isEnabled() }
        try? FileManager.default.removeItem(at: root)
    }

    var cli: InProcessCanvasCLI { InProcessCanvasCLI(control, caller: .intakeRunner(intake)) }
    var maker: CanvasCompMaker { CanvasCompMaker(cli: cli, readyAttempts: 80, readyInterval: .milliseconds(250)) }

    /// Makes revision `r` the way ProviderHost finalizes one: the maker fills the draft, the folder becomes `r<n>` with a manifest.
    @discardableResult
    func makeRevision(_ visual: String, r: Int, ndjson: String?) async throws -> CanvasCompResult {
        let id = VisualID(rawValue: visual)!, tapes = TapeStore(intakeDirectory: intakeDir)
        let draft = tapes.visualsDirectory(id).appendingPathComponent("draft-\(r)", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        if let ndjson { try Data(ndjson.utf8).write(to: draft.appendingPathComponent(CanvasCompFiles.source)) }
        let attempt = CanvasCompAttempt(visualID: visual, base: r > 1 ? "\(visual)-r\(r - 1)" : "\(visual)-job-spike-r\(r)-base", anchors: r == 1,
                                        staging: CanvasCompAttempt.stagingID(visualID: visual, job: "spike-r\(r)", attempt: 1), author: "thread")
        _ = try await maker.makeAttempt(intake: intake, attempt: attempt, draft: draft)
        let result = try await maker.keep(intake: intake, attempt: attempt, revision: r, draft: draft)
        let manifest = VisualManifest(provider: "fd.comp.canvas", providerVersion: "1.0.0", kind: "comp.flow", title: "Pairing", entry: result.entry,
                                      states: result.states, sizes: result.sizes, pins: .element, madeOnCheckpoint: 1, madeBy: .round("refine-1"),
                                      primary: true, files: try CanvasCompRevision.files(in: draft))
        try CanvasCompRevision.write(manifest, to: draft.appendingPathComponent("manifest.json"))
        try FileManager.default.moveItem(at: draft, to: tapes.revisionDirectory(id, r: r))
        let ref = RevisionRef(visualID: id, r: r)
        try CanvasCompRevision.write(BlockState(representations: [ref], primary: ref), to: tapes.visualsDirectory(id).appendingPathComponent("block.json"))
        return result
    }

    var store: DiskVisualStore { DiskVisualStore(intakeDirectory: intakeDir) }
    func artifact(_ visual: String, r: Int) throws -> CanvasArtifact {
        let rev = try XCTUnwrap(store.revision(VisualID(rawValue: visual)!, r: r))
        return try XCTUnwrap(CanvasCompHost.artifact(rev, store: store), "no consistent canvas.ref.json in r\(r)")
    }
    func nodes(_ visual: String, r: Int) throws -> [String: Any] {
        let data = try XCTUnwrap(store.read(VisualID(rawValue: visual)!, r: r, name: "export/checkpoint.json", offset: 0, limit: 10_000_000)).data
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap((object["document"] as? [String: Any])?["nodes"] as? [String: Any])
    }
    func head(_ canvas: String) async throws -> (String, String) {
        let list = try CanvasJSON.parse(Data(try await control.appRequest(WireCanvasRequest(operation: "apply", canvasId: canvas, json: #"{"kind":"checkpoint.list"}"#)).utf8), maxBytes: 32 << 20)
        return (list["revision"]?.text ?? "", list["branchId"]?.text ?? "")
    }

    /// Spike 1, 2 and 3, end to end: a comp made headlessly as the intake's runner; the revision mounted read-only at its
    /// exact checkpoint after a newer one exists, with the head unmoved; a text-only edit keeps every element id and saves
    /// as `<visual>-r2`, which ThreadRunner's finalizer turns into revision 2, made by you.
    func testSpikeACompIsMadeHeadlesslyMountedReadOnlyAtItsCheckpointAndATextEditKeepsEveryElementID() async throws {
        // 1. Headless create and stream, with the intake's authority and no tab.
        let made = try await makeRevision("pairing", r: 1, ndjson: Self.ndjson)
        XCTAssertEqual(made.states, ["home", "settings"]); XCTAssertEqual(made.sizes, ["phone", "desktop"])
        let r1 = try artifact("pairing", r: 1)
        XCTAssertEqual(r1.checkpointID, "pairing-r1"); XCTAssertEqual(r1.createdBy, "thread")
        let files = Set(try XCTUnwrap(store.revision(VisualID(rawValue: "pairing")!, r: 1)).manifest.files.map(\.path))
        XCTAssertTrue(files.isSuperset(of: ["canvas.ref.json", "export/home@phone.html", "export/settings@desktop.html", "export/checkpoint.json",
                                            "snapshot@home-phone.png", "snapshot@settings-phone.png", "snapshot@home-desktop.png"]), "\(files.sorted())")
        // Wave 2 stream E: a build whose CLI offers the canvas player exports it, and the revision names it for the phone.
        let offersPlayer = CanvasArguments.help.contains("--player")
        XCTAssertEqual(files.isSuperset(of: ["export/player.html", "export/player.js", "export/document.json"]), offersPlayer, "\(files.sorted())")
        let ref = try JSONDecoder().decode(CanvasCompRef.self, from: XCTUnwrap(store.read(VisualID(rawValue: "pairing")!, r: 1, name: "canvas.ref.json", offset: 0, limit: 65_536)).data)
        XCTAssertEqual(ref.player, offersPlayer ? "export/player.html" : nil)
        // The entry is the export's own: the static default page, or `index.html` from a player export that writes one.
        XCTAssertEqual(made.entry, files.contains("export/index.html") ? "export/index.html" : "export/home@phone.html")
        let png = try XCTUnwrap(store.read(VisualID(rawValue: "pairing")!, r: 1, name: "snapshot@home-phone.png", offset: 0, limit: 10_000_000)).data
        let shot = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertGreaterThanOrEqual(shot.pixelsWide, 390, "a phone-wide picture")
        XCTAssertFalse(VisualBlockView.isBlank(try XCTUnwrap(NSImage(data: png))), "the canvas's snapshot of home@phone is not blank")
        evidence.append("1: made pairing-r1 headless as intakeRunner, \(files.count) files, snapshot \(shot.pixelsWide)x\(shot.pixelsHigh), player \(ref.player ?? "none")")

        // 3 (and the restricted edit): text only, through the attachment model's edit mode; saving makes pairing-r2.
        var saved: CanvasArtifact?
        let edit = CanvasAttachmentModel(artifact: r1, mode: .edit, nextCheckpointID: "pairing-r2", engine: control) { saved = $0 }
        try await edit.mount()
        try await edit.beginEdit()
        try await edit.setText(nodeId: "home-title", "Welcome back")
        do { try await edit.send(#"{"eventId":"bad","actorId":"you","scopeId":"root","branchId":"main","baseRevision":"x","transactionId":"bad","operations":[{"op":"remove","nodeId":"home-go"}]}"#); XCTFail("edit mode sent a structural change") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "mode_refused") }
        try await edit.save()
        XCTAssertEqual(saved?.checkpointID, "pairing-r2")
        try await CanvasCompRevision.finalizeEdit(CanvasCompEditJob(visualID: "pairing", revision: 2), intakeDirectory: intakeDir, intake: intake,
                                                  maker: maker, madeOnCheckpoint: 1)
        let r2 = try XCTUnwrap(store.revision(VisualID(rawValue: "pairing")!, r: 2))
        XCTAssertEqual(r2.manifest.madeBy, .you); XCTAssertEqual(r2.manifest.parent, 1)
        XCTAssertEqual(try artifact("pairing", r: 2).createdBy, "you")
        XCTAssertEqual(store.blockState(VisualID(rawValue: "pairing")!)?.primary.r, 2)
        let before = try nodes("pairing", r: 1), after = try nodes("pairing", r: 2)
        XCTAssertEqual(Set(before.keys), Set(after.keys), "a text edit keeps every element id")
        XCTAssertEqual(((after["home-title"] as? [String: Any])?["props"] as? [String: Any])?["text"] as? String, "Welcome back")
        XCTAssertEqual(((before["home-title"] as? [String: Any])?["props"] as? [String: Any])?["text"] as? String, "Welcome", "r1 is unchanged")
        evidence.append("3: \(before.count) element ids identical across the text edit; r2 made by you")

        // 2. Read-only at r1's exact checkpoint, while r2 is the head: the mount answers r1's pages and moves nothing.
        let headBefore = try await head(r1.canvasID)
        let viewer = CanvasAttachmentModel(artifact: r1, mode: .readOnly, nextCheckpointID: "pairing-r2", engine: control) { _ in XCTFail("read-only saved") }
        try await viewer.mount()
        try viewer.show(screen: "home", viewport: "phone")
        let page = try String(contentsOf: try XCTUnwrap(viewer.pageURL), encoding: .utf8)
        XCTAssertTrue(page.contains(">Welcome<") && !page.contains("Welcome back"), "the mount is r1's page, not the head's")
        XCTAssertEqual(viewer.manifest?.checkpointId, "pairing-r1")
        do { try await viewer.send(#"{"kind":"checkpoint.create","eventId":"x","actorId":"you","checkpointId":"pairing-r2","scopeId":"root","expectedRevision":"x","label":"x","parentCheckpointId":null,"capture":null}"#); XCTFail("read-only wrote") }
        catch let error as CanvasControlError { XCTAssertEqual(error.code, "mode_refused") }
        let headAfter = try await head(r1.canvasID)
        XCTAssertEqual(headBefore.0, headAfter.0, "the read-only mount never moves the head"); XCTAssertEqual(headBefore.1, headAfter.1)
        evidence.append("2: r1 mounted read-only while head=\(headAfter.0)@\(headAfter.1), unmoved")
    }

    func testCompsRefuseWithCanvasDisabledAndTheAppClosedIsAppNotRunning() async throws {
        let off = CanvasControl(root: root.appendingPathComponent("Off"), resources: Self.repo.appendingPathComponent("Resources/Canvas/production"), enabled: { false }, ownerProject: { _ in nil })
        off.intakeProject = { [intake, project] in $0 == intake ? project : nil }
        let draft = root.appendingPathComponent("draft"); try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        let attempt = CanvasCompAttempt(visualID: "x", base: "x-job-j-base", anchors: true, staging: "x-job-j-a1", author: "round")
        do { _ = try await CanvasCompMaker(cli: InProcessCanvasCLI(off, caller: .intakeRunner(intake))).makeAttempt(intake: intake, attempt: attempt, draft: draft); XCTFail() }
        catch { XCTAssertEqual(error as? CanvasCompError, .canvasDisabled) }
        // The real binary with no app behind its socket: `flightdeck` exits 69 and the job says so.
        // The CLI as the app embeds it (its frameworks resolve beside it); no app is launched: the socket is a path nobody serves.
        let cliPath = Self.repo.appendingPathComponent("DerivedData/Build/Products/Debug/Flight Deck.app/Contents/MacOS/flightdeck")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: cliPath.path), "no built flightdeck")
        var env = ProcessInfo.processInfo.environment
        // Short on purpose: a unix socket path over 103 bytes is refused before it ever tests "nobody listens".
        let nobody = "/tmp/fd-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: nobody) }
        env["FLIGHT_DECK_CONTROL_SOCKET"] = nobody
        do { _ = try await CanvasCompMaker(cli: FlightdeckCanvasCLI(executable: cliPath, environment: env)).makeAttempt(intake: intake, attempt: attempt, draft: draft); XCTFail() }
        catch { XCTAssertEqual(error as? CanvasCompError, .appNotRunning) }
    }

    /// The annotation mode's comment becomes a pin of the revision, through `annotation.list`.
    func testACommentInAnnotationModeIsMirroredAsAPinOfThatRevision() async throws {
        try await makeRevision("pairing", r: 1, ndjson: Self.ndjson)
        let r1 = try artifact("pairing", r: 1)
        let model = CanvasAttachmentModel(artifact: r1, mode: .annotate, nextCheckpointID: "pairing-r2", engine: control) { _ in }
        try await model.mount()
        try await model.addComment(nodeId: "home-go", "Make this the primary action")
        var mirrored: [VisualPin] = []
        CanvasCompHost.engine = control
        CanvasCompHost.onPins = { _, pins in mirrored = pins }
        await CanvasCompHost.mirrorPins(r1)
        XCTAssertEqual(mirrored.map(\.target.element), ["home-go"])
        XCTAssertEqual(mirrored.first?.note, "Make this the primary action")
        XCTAssertEqual(mirrored.first?.revision, 1)
        // ThreadRunner's half writes them where release reads them.
        try CanvasCompRevision.writePins(mirrored, intakeDirectory: intakeDir, visualID: "pairing", revision: 1)
        XCTAssertEqual(store.pins(VisualID(rawValue: "pairing")!, r: 1)?.pins, mirrored)
    }

    /// VisualRenderHost asks the canvas: a stored snapshot is used as it is, and one the canvas did not take is drawn by
    /// the canvas's snapshotter from the stored export (layout proved final; no page is built here).
    func testVisualRenderHostTakesCompPicturesFromTheCanvas() async throws {
        try await makeRevision("pairing", r: 1, ndjson: Self.ndjson)
        let host = VisualRenderHost(store: store)
        let stored = try await host.render(VisualID(rawValue: "pairing")!, r: 1, key: VisualSnapshotKey(state: "home", size: "phone"))
        XCTAssertEqual(stored.png, store.read(VisualID(rawValue: "pairing")!, r: 1, name: "snapshot@home-phone.png", offset: 0, limit: 10_000_000)?.data)
        let drawn = try await host.render(VisualID(rawValue: "pairing")!, r: 1, key: VisualSnapshotKey(state: "settings", size: "desktop"))
        XCTAssertTrue(Self.drewSomething(drawn.png), "the canvas drew settings@desktop")
        XCTAssertEqual(drawn.status, .rendered(width: 1000, height: 700))
    }

    func testTheBundledCompProviderPassesProviderCheck() async {
        let report = await ProviderCheck.run(folder: Self.repo.appendingPathComponent("Resources/VisualProviders/fd.comp.canvas"), runSamples: false)
        XCTAssertEqual(report.exitCode, 0, report.text)
    }

    // MARK: - The Mac body, looked at

    /// `layer.render(in:)` as `PlanningRender` does (`cacheDisplay` drops layer-backed content), then the web view's own
    /// snapshot painted where it sits, since a web view's content is not in its layer.
    private func image(of block: VisualBlockView) async -> NSImage? {
        block.layoutSubtreeIfNeeded()
        let size = block.bounds.size, scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let graphics = NSGraphicsContext(bitmapImageRep: rep), let layer = block.layer else { return nil }
        let context = graphics.cgContext
        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        context.translateBy(x: 0, y: size.height * scale)
        context.scaleBy(x: scale, y: -scale)
        layer.render(in: context)
        if let web = find(WKWebView.self, in: block), let shot = try? await web.takeSnapshot(configuration: nil),
           let cg = shot.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let frame = web.convert(web.bounds, to: block)
            context.saveGState()
            context.translateBy(x: frame.minX, y: frame.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(cg, in: CGRect(origin: .zero, size: frame.size))
            context.restoreGState()
        }
        let image = NSImage(size: size); image.addRepresentation(rep)
        return image
    }
    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let hit = view as? T { return hit }
        for child in view.subviews { if let hit = find(type, in: child) { return hit } }
        return nil
    }
    /// Yields the main actor, so SwiftUI's tasks and WebKit's callbacks run.
    private func settle(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    /// Something other than the page background was drawn: every pixel is looked at.
    static func drewSomething(_ png: Data) -> Bool {
        guard let rep = NSBitmapImageRep(data: png), rep.pixelsWide > 0, let first = rep.colorAt(x: 0, y: 0) else { return false }
        for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) where rep.colorAt(x: x, y: y) != first { return true }
        }
        return false
    }

    func testCompBlockInEachModeRender() async throws {
        try await makeRevision("pairing", r: 1, ndjson: Self.ndjson)
        CanvasCompHost.engine = control
        CanvasCompHost.enabled = { true }
        let model = VisualBlockModel.load(id: "pairing", pending: false, store: store)
        XCTAssertTrue(model.hasStoryboard, "a comp flow with two screens has a storyboard")
        let block = VisualBlockView(model: model, caption: "Pairing", store: store)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 760, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: PlanningRender.defaultAppearance)
        let height = VisualBlockLayout.height(for: model, width: 760)
        block.frame = NSRect(x: 0, y: 0, width: 760, height: max(height, 600))
        window.contentView = block
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        block.setWantsPictures(true)
        await settle(0.3)
        var shots: [(String, NSImage?)] = [("picture", await image(of: block))]
        block.goLive()
        XCTAssertTrue(block.holdsComp, "the comp body mounted")
        for _ in 0..<80 where find(WKWebView.self, in: block)?.url == nil { await settle(0.1) }
        await settle(1.5)
        XCTAssertNotNil(find(WKWebView.self, in: block)?.url, "the read-only mount loaded a page")
        shots.append(("read-only", await image(of: block)))
        block.setCompMode(.edit); await settle(2.5)
        XCTAssertTrue(block.drawState.contains("editing text"), block.drawState)
        shots.append(("edit", await image(of: block)))
        block.setCompMode(.annotate); await settle(1.5)
        shots.append(("comment", await image(of: block)))
        block.chooseState("settings"); await settle(1.5)
        shots.append(("storyboard-settings", await image(of: block)))
        block.goSnapshot()
        XCTAssertFalse(block.holdsComp)
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (name, image) in shots {
            guard let tiff = image?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { XCTFail("no \(name) image"); continue }
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("comp-block-\(name).png"))
        }
    }
}

/// The comps go-live check (spec §8 "Annotations", R9): the app's `IntakeThreadInbox` appends one thread message per
/// `messageID`, with the thread opened on the comp's visual, however often the canvas delivers it.
@MainActor
final class IntakeCompInboxTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("comp-inbox-" + UUID().uuidString, isDirectory: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testEachMessageIDIsOneMessageInTheCompsThreadHoweverOftenItIsDelivered() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let intake = UUID()
        var kicks = 0
        let inbox = IntakeCompInbox(target: { $0 == intake ? .open(self.dir) : .gone },
                                    integrator: { _ in ModelChoice(agent: .claude, model: "m", effort: "high") },
                                    reader: { _ in EmptyThreadStore() }, kick: { _ in kicks += 1 })
        let thread = CanvasCompThread.thread(intake: intake, visual: "pairing", reader: EmptyThreadStore())
        XCTAssertEqual(thread, CanvasCompThread.fixed(intake: intake, visual: "pairing"), "the same thread every time")
        let message = IntakeThreadMessage(intakeID: intake, threadID: thread.raw.uuidString, text: "[Flight Deck Canvas feedback]", source: "canvas",
                                          action: "send-comments", canvasID: "c1", checkpointID: "pairing-r1", elementID: "home-go",
                                          subjectRevision: "rev3", messageID: "msg-1", visualID: "pairing")
        try inbox.deliver(message); try inbox.deliver(message); try inbox.deliver(message)
        var second = message; second.messageID = "msg-2"
        try inbox.deliver(second)
        let log = ThreadCommandStore(intakeDirectory: dir).commands(after: 0).map(\.command)
        XCTAssertEqual(log, [
            .open(thread, ThreadAnchor(visualID: "pairing", elementID: "home-go"), title: "Comments on the comp", agent: .claude, model: "m", effort: "high"),
            .message(thread, text: "[Flight Deck Canvas feedback]", messageID: "msg-1", source: "canvas", elementID: "home-go", subjectRevision: "rev3"),
            .message(thread, text: "[Flight Deck Canvas feedback]", messageID: "msg-2", source: "canvas", elementID: "home-go", subjectRevision: "rev3"),
        ])
        XCTAssertEqual(kicks, 4)
        do { try inbox.deliver(IntakeThreadMessage(intakeID: UUID(), threadID: thread.raw.uuidString, text: "x", source: "canvas", action: "send-comments",
                                                   canvasID: "c", checkpointID: "", elementID: "", subjectRevision: "", messageID: "m")); XCTFail() }
        catch { XCTAssertEqual(error as? IntakeThreadInboxError, .rejected("unknown_intake")) }
    }
}
