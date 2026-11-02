import AppKit
import WebKit
import Foundation
import Darwin

/// Task 11 acceptance modes of the WebKit harness: the F2 recovery hunt, the real-WebKit crash matrix, and segmented latency.
/// Every number printed here is measured on the machine and OS the harness runs on, which each line reports.

// MARK: - F2 recovery: one sample, shared by the case and the hunt

struct F2Sample {
    var index: Int?
    var oldInstance = "", newInstance = "", hostFailure = "none", shellStatus = "?", coordinator = "?"
    var seqBefore: Int64 = 0, seqAfter: Int64 = 0
    var recoveredMs = -1, settledMs = -1
    var timeline: [String] = []
    var line: String {
        "F2 SAMPLE \(index.map(String.init) ?? "-"): old=\(oldInstance.prefix(8)) new=\(newInstance.prefix(8)) recoveredMs=\(recoveredMs) settledMs=\(settledMs) seq=\(seqBefore)->\(seqAfter) host.failure=\(hostFailure) coordinator=\(coordinator) shell=\"\(shellStatus)\" timeline=[\(timeline.joined(separator: ", "))]"
    }
}

extension CanvasWebKitHarness {
    /// The F2 scenario: a project adapter on a committed screen loses its web process; with no new command the committed
    /// screen, its region and picking mode must come back. The assertions are the ones the F2 case has always had.
    @MainActor static func f2Sample(index: Int?) async throws -> F2Sample {
        var sample = F2Sample(index: index)
        let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
        try await w.seed()
        let chosen = await w.select(); try check(chosen == "ok", "selection: " + chosen)
        _ = try await js(w.runtime, "return String(await window.webkit.messageHandlers.canvas.postMessage(" + CanvasJSON.string(CanvasJSON.object([("transportVersion", .number(1)), ("canvasId", .string("canvas")), ("lease", .object([("instanceId", .string(w.coordinator.lease!.instanceId)), ("generation", .string(w.coordinator.lease!.generation))])), ("method", .string("adapterRegion")), ("payload", try CanvasJSON.parse(Data(#"{"x":300,"y":45,"width":600,"height":400}"#.utf8)))]).json).json + "));")
        try await Task.sleep(nanoseconds: 1_500_000_000)   // let the shell's own placement settle
        let placed = w.host.current!.view.frame
        try check(placed.minX > 0 && placed != NSRect(x: 0, y: 0, width: 800, height: 600), "the adapter was never placed: \(placed)")
        let live = w.host.info!
        _ = try await w.host.call(#"{"channel":"canvas-project-1","nonce":"\#(live.nonce)","instance":"\#(live.instanceId)","id":1,"kind":"pickmode","payload":{"enabled":true}}"#)
        let seqBefore = try w.storage.load(canvasId: "canvas").lastSeq
        let old = live.instanceId
        sample.oldInstance = old; sample.seqBefore = seqBefore
        // What happens, in order and when, after the process is lost.
        let started = Date()
        let stamp = { Int(Date().timeIntervalSince(started) * 1000) }
        let previous = w.host.onViewChanged
        w.host.onViewChanged = { view in sample.timeline.append("view\(view == nil ? "-" : "+")@\(stamp())ms"); previous?(view) }
        try w.killAdapterProcess()
        sample.timeline.append("killed@0ms")
        var newSeenAt = -1, settledAt = -1
        let end = Date().addingTimeInterval(15)
        var restored = false
        while Date() < end {
            if let id = w.host.current?.id, id != old {
                if newSeenAt < 0 { newSeenAt = stamp(); sample.newInstance = id }
                if (try? await w.page("return String(document.querySelectorAll('[data-fd-node=orders] tr').length);")) == "2" { settledAt = stamp(); restored = true; break }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        sample.recoveredMs = newSeenAt; sample.settledMs = settledAt
        let status = (try? await js(w.runtime, "return document.querySelector('#status')?.textContent ?? '';")) ?? "?"
        sample.shellStatus = status; sample.hostFailure = String(describing: w.host.failure); sample.coordinator = w.coordinator.state.rawValue
        sample.seqAfter = (try? w.storage.load(canvasId: "canvas").lastSeq) ?? -1
        try check(restored, "the recovered adapter never showed the committed screen without a new command (instance \(String(describing: w.host.current?.id)), host failure \(String(describing: w.host.failure)), shell status \(status)) :: \(sample.line)")
        let frame = w.host.current!.view.frame
        try check(frame == placed, "the region was not restored: \(frame) instead of \(placed)")
        let node = try await w.page("return document.querySelector('[data-fd-node=save]').getBoundingClientRect().x + ',' + document.querySelector('[data-fd-node=save]').getBoundingClientRect().y;")
        let parts = node.split(separator: ",").compactMap { Double($0) }
        w.host.simulatePick(x: parts[0] + 4, y: parts[1] + 4)
        let picked = try await w.wait(5) {
            let now = w.host.info!
            let reply = try await w.host.call(#"{"channel":"canvas-project-1","nonce":"\#(now.nonce)","instance":"\#(now.instanceId)","id":2,"kind":"takepick","payload":{}}"#)
            return try CanvasJSON.parse(Data(reply.utf8))["nodeId"]?.text == "save"
        }
        try check(picked, "picking mode was not restored :: \(sample.line)")
        try check(try w.storage.load(canvasId: "canvas").lastSeq == seqBefore, "recovery wrote to the journal")
        return sample
    }

    /// The F2 recovery cycle only, `samples` times in ONE launch, never the whole suite. Each sample is a fresh world, so a
    /// failure cannot be an artefact of the previous cycle, and each prints instance, host, shell, seq and timing. A failing sample
    /// is recorded and the loop continues, so the run reports a rate, not just the first failure.
    @MainActor static func f2Hunt() async throws {
        let samples = Int(ProcessInfo.processInfo.environment["FD_F2_SAMPLES"] ?? "") ?? 20
        print("F2 HUNT BEGIN: \(samples) samples in one launch; os \(ProcessInfo.processInfo.operatingSystemVersionString)")
        var passed: [F2Sample] = [], failed: [String] = []
        for i in 1...samples {
            do { let s = try await f2Sample(index: i); passed.append(s); print(s.line + " PASS") }
            catch { failed.append("sample \(i): \(error)"); print("F2 SAMPLE \(i) FAIL: \(error)") }
        }
        let settled = passed.map(\.settledMs).sorted(), recovered = passed.map(\.recoveredMs).sorted()
        func pct(_ xs: [Int], _ p: Double) -> Int { xs.isEmpty ? -1 : xs[min(xs.count - 1, Int((Double(xs.count) * p).rounded(.up)) - 1)] }
        print("F2 HUNT SUMMARY: \(passed.count)/\(samples) passed; new instance visible p50 \(pct(recovered, 0.5)) ms p95 \(pct(recovered, 0.95)) max \(recovered.last ?? -1) ms; settled screen p50 \(pct(settled, 0.5)) ms p95 \(pct(settled, 0.95)) max \(settled.last ?? -1) ms")
        if !failed.isEmpty { throw Failure(description: "F2 HUNT FAIL: \(failed.count) of \(samples) samples failed: " + failed.joined(separator: " || ")) }
        print("F2 HUNT PASS: \(samples)/\(samples)")
    }
}

// MARK: - Real WebKit crash matrix

/// Forwards every bridge call and records how long the native handler took, per method; optionally drops one append reply
/// (the durable commit happened, the engine never hears about it).
@MainActor final class TimingProbe: NSObject, WKScriptMessageHandlerWithReply {
    let bridge: CanvasBridge
    var nativeMs: [String: [Double]] = [:]
    var loseNextAppendReply = false
    /// The next call of this method is accepted and never answered: the page's read stays pending at the native bridge, so a
    /// test can lose the web process at a known point of recovery instead of racing it.
    var holdMethod: String?
    var onHeld: (() -> Void)?
    /// A reply handler that is dropped unanswered makes WebKit fail the page's call at once ("did not respond"), so a held read keeps its handler alive.
    private var heldReplies: [(Any?, String?) -> Void] = []
    init(_ bridge: CanvasBridge) { self.bridge = bridge }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        let method = (message.body as? String).flatMap { try? CanvasJSON.parse(Data($0.utf8)) }?["method"]?.text ?? "?"
        if let held = holdMethod, held == method { holdMethod = nil; heldReplies.append(replyHandler); onHeld?(); return }
        let started = DispatchTime.now().uptimeNanoseconds
        bridge.userContentController(controller, didReceive: message) { [self] response, error in
            nativeMs[method, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6)
            if loseNextAppendReply && method == "append" && error == nil { loseNextAppendReply = false; replyHandler(nil, "ack-lost") }
            else { replyHandler(response, error) }
        }
    }
    static func attach(to world: AdapterWorld) -> TimingProbe { attach(to: world.runtime) }
    static func attach(to runtime: CanvasWebView) -> TimingProbe {
        let probe = TimingProbe(runtime.bridge)
        let controller = runtime.view.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "canvas", contentWorld: .page)
        controller.addScriptMessageHandler(probe, contentWorld: .page, name: "canvas")
        return probe
    }
}

@MainActor extension CanvasWebKitHarness {
    static func flag(_ value: CanvasJSON?) -> Bool? { if case .bool(let b)? = value { return b }; return nil }
    static func headJSON(_ world: AdapterWorld) async throws -> CanvasJSON {
        try CanvasJSON.parse(Data(try await js(world.runtime, "const e=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({revision:e.state.revision,branchId:e.state.branchId,seq:e.lastSeq});").utf8))
    }
    static func stateHash(_ world: AdapterWorld) async throws -> String {
        try CanvasJSON.parse(Data(try await js(world.runtime, "return JSON.stringify(JSON.parse(window.flightdeckCanvas.inspect()).state);").utf8)).hash
    }
    /// A workload of recorded commands. Built against a live head once (the control run); every fault run sends the same bytes.
    static func buildWorkload(_ w: AdapterWorld) async throws -> [String] {
        var commands: [String] = []
        func run(_ build: (CanvasJSON) -> String) async throws {
            let head = try await headJSON(w), command = build(head)
            commands.append(command)
            let reply = try CanvasJSON.parse(Data(try await w.coordinator.apply(command).utf8))
            try require(reply["lastSeq"]?.integer != nil, "control command failed: \(reply.json)")
        }
        try await run { h in #"{"eventId":"w1","actorId":"p","scopeId":"root","branchId":"\#(h["branchId"]!.text!)","baseRevision":"\#(h["revision"]!.text!)","transactionId":"t1","operations":[{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"title","type":"text","props":{"text":"one"},"children":[]}}]}"# }
        try await run { h in #"{"kind":"checkpoint.create","eventId":"w2","actorId":"p","checkpointId":"C1","scopeId":"root","expectedRevision":"\#(h["revision"]!.text!)","label":"C1","parentCheckpointId":null,"capture":null}"# }
        try await run { h in #"{"eventId":"w3","actorId":"p","scopeId":"root","branchId":"\#(h["branchId"]!.text!)","baseRevision":"\#(h["revision"]!.text!)","transactionId":"t3","operations":[{"op":"text","nodeId":"title","text":"two"}]}"# }
        try await run { h in #"{"eventId":"w4","actorId":"p","scopeId":"root","branchId":"\#(h["branchId"]!.text!)","baseRevision":"\#(h["revision"]!.text!)","transactionId":"t4","operations":[{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"note","type":"text","props":{"text":"three"},"children":[]}}]}"# }
        return commands
    }
    static func journal(_ w: AdapterWorld) throws -> [String] {
        try w.storage.load(canvasId: "canvas", fullReplay: true).events.map { "\($0.seq):" + String(decoding: $0.body, as: UTF8.self) }
    }
    static func waitReady(_ w: AdapterWorld, replacing old: CanvasEngineLease?, seconds: Double = 30) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if w.coordinator.state == .ready, w.coordinator.lease != old { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Failure(description: "the engine never became ready again: \(w.coordinator.state.rawValue) \(w.coordinator.failure ?? "")")
    }
    /// Ends exactly this shell's WebContent process. A replacement that has only just been made has no process until its first load starts.
    static func killShell(_ w: AdapterWorld) async throws {
        var pid: Int32 = 0
        for _ in 0..<200 {
            pid = (w.runtime.view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
            if pid > 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try require(pid > 0 && pid != getpid() && kill(pid, SIGKILL) == 0, "could not end the shell's WebContent process")
    }

    /// Crash before append, after commit and before acknowledgment, after publication, during recovery and during engine
    /// replacement, on real WebKit and real SQLite storage, each compared with an unfaulted control: the same journal bytes, the same
    /// state hash, and the acknowledgment the original retry receives.
    @MainActor static func faults() async throws {
        print("FAULTS BEGIN: os \(ProcessInfo.processInfo.operatingSystemVersionString)")
        let control = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil)
        let commands = try await buildWorkload(control)
        let expectedJournal = try journal(control), expectedHash = try await stateHash(control)
        control.cleanup()
        try require(expectedJournal.count == commands.count, "control journal has \(expectedJournal.count) events for \(commands.count) commands")
        print("FAULTS CONTROL: \(commands.count) commands, journal \(expectedJournal.count) events, state hash \(expectedHash.prefix(16))")

        func settle(_ w: AdapterWorld, from index: Int, label: String) async throws {
            for command in commands[index...] { _ = try await w.coordinator.apply(command) }
            let events = try journal(w), hash = try await stateHash(w)
            try require(events == expectedJournal, "\(label): the committed journal differs from the control")
            try require(hash == expectedHash, "\(label): the committed state hash differs from the control")
        }
        for step in 0..<commands.count {
            // 1. Crash before the native append: the storage transaction dies before COMMIT.
            do {
                let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
                for command in commands[..<step] { _ = try await w.coordinator.apply(command) }
                let before = try w.storage.load(canvasId: "canvas").lastSeq, hash = try await stateHash(w)
                w.storage.beforeCommit = { throw CanvasStorageError.invalid("crash-before-append") }
                do { _ = try await w.coordinator.apply(commands[step]); throw Failure(description: "step \(step + 1): a crashed append was acknowledged") } catch is CanvasControlError {}
                w.storage.beforeCommit = nil
                try require(try w.storage.load(canvasId: "canvas").lastSeq == before, "step \(step + 1): the crash left a record")
                try require(try await stateHash(w) == hash, "step \(step + 1): the engine published a candidate that was never committed")
                let retry = try CanvasJSON.parse(Data(try await w.coordinator.apply(commands[step]).utf8))
                try require(flag(retry["duplicate"]) == false && retry["firstSeq"]?.integer == Int64(step + 1), "step \(step + 1): the retry acknowledgment differs from the control: \(retry.json)")
                try await settle(w, from: step + 1, label: "before-append@\(step + 1)")
            }
            // 2. Crash after the commit and before the acknowledgment reaches the engine: durable, unacknowledged.
            do {
                let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
                let probe = TimingProbe.attach(to: w)
                for command in commands[..<step] { _ = try await w.coordinator.apply(command) }
                probe.loseNextAppendReply = true
                do { _ = try await w.coordinator.apply(commands[step]); throw Failure(description: "step \(step + 1): a lost acknowledgment was reported as success") } catch is CanvasControlError {}
                try require(try w.storage.load(canvasId: "canvas").lastSeq == Int64(step + 1), "step \(step + 1): the commit is not durable before the lost acknowledgment")
                let retry = try CanvasJSON.parse(Data(try await w.coordinator.apply(commands[step]).utf8))
                try require(flag(retry["duplicate"]) == true && retry["firstSeq"]?.integer == Int64(step + 1) && retry["lastSeq"]?.integer == Int64(step + 1), "step \(step + 1): the retry did not return the original acknowledgment: \(retry.json)")
                try require(try w.storage.load(canvasId: "canvas").lastSeq == Int64(step + 1), "step \(step + 1): the retry appended again")
                try await settle(w, from: step + 1, label: "after-commit@\(step + 1)")
            }
            // 3. Crash after publication: the web process is lost once the commit was acknowledged and rendered.
            do {
                let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
                for command in commands[...step] { _ = try await w.coordinator.apply(command) }
                let published = try await stateHash(w), old = w.coordinator.lease
                try await killShell(w); try await waitReady(w, replacing: old)
                try require(try await stateHash(w) == published, "step \(step + 1): the recovered engine's state differs from what was published")
                let retry = try CanvasJSON.parse(Data(try await w.coordinator.apply(commands[step]).utf8))
                try require(flag(retry["duplicate"]) == true && retry["firstSeq"]?.integer == Int64(step + 1), "step \(step + 1): the retry after a crash was not the original acknowledgment: \(retry.json)")
                try await settle(w, from: step + 1, label: "after-publication@\(step + 1)")
            }
            print("FAULTS STEP \(step + 1) PASS: before-append, after-commit, after-publication")
        }
        // 4. Crash during recovery: the replacement is lost while its first journal read is pending at the native bridge. The probe
        //    accepts that read and never answers it, so the engine is provably inside recovery (booted, load answered, replay
        //    asking for the journal) when the second process dies; nothing here is a timing race.
        do {
            let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
            for command in commands { _ = try await w.coordinator.apply(command) }
            var old = w.coordinator.lease
            var held = false, heldProbes: [TimingProbe] = []
            w.runtimeHook = { runtime in let probe = TimingProbe.attach(to: runtime); probe.holdMethod = "events"; probe.onHeld = { held = true }; heldProbes.append(probe) }
            try await killShell(w)
            let end = Date().addingTimeInterval(30)
            while Date() < end && !held { try await Task.sleep(nanoseconds: 5_000_000) }
            try require(held, "the replacement never asked for its journal (state \(w.coordinator.state.rawValue), \(w.coordinator.failure ?? "no failure"))")
            try require(w.coordinator.lease != old, "the first loss never produced a replacement")
            let during = w.coordinator.state
            try require(during == .replaying, "the replacement was not in recovery when its journal read was held: \(during.rawValue)")
            w.runtimeHook = nil; old = w.coordinator.lease
            try await killShell(w)                              // the replacement dies with its journal read pending
            try await waitReady(w, replacing: old)
            let recoveredHash = try await stateHash(w), recoveredJournal = try journal(w)
            try require(recoveredHash == expectedHash && recoveredJournal == expectedJournal, "a loss during recovery changed what was committed (state when hit: \(during.rawValue))")
            let retry = try CanvasJSON.parse(Data(try await w.coordinator.apply(commands[3]).utf8))
            try require(flag(retry["duplicate"]) == true && retry["firstSeq"]?.integer == 4, "retry after a loss during recovery: \(retry.json)")
            print("FAULTS RESTORE PASS: replacement killed with its first recovery journal read (bridge method events, after seq 0) held at the native bridge, coordinator state \(during.rawValue); recovered to the control hash; original retry duplicate")
        }
        // 5. Engine replacement while a command is in flight, at four delays so it lands before the command starts, while it runs,
        //    and after it committed; and a stale lease at storage.
        var outcomes: [String] = []
        for delay in [UInt64(0), 2_000_000, 6_000_000, 25_000_000] {
            let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
            for command in commands[..<3] { _ = try await w.coordinator.apply(command) }
            let old = w.coordinator.lease!, oldRuntime = w.runtime
            let flight = Task { @MainActor () -> String in do { return try await w.coordinator.apply(commands[3]) } catch { return "refused: \(error)" } }
            if delay > 0 { try await Task.sleep(nanoseconds: delay) } else { await Task.yield() }
            w.coordinator.processLost(old)                // swift revokes this engine and issues another
            let outcome = await flight.value
            try await waitReady(w, replacing: old)
            // The old runtime's callback and a late append under the old lease have no standing.
            let probe = CanvasJSON.object([("transportVersion", .number(1)), ("canvasId", .string("canvas")), ("lease", try CanvasJSON.parse(JSONEncoder().encode(old))), ("method", .string("load")), ("payload", .null)]).json
            do { _ = try oldRuntime.bridge.request(probe); throw Failure(description: "the replaced engine's callback was accepted") } catch is CanvasControlError {}
            let committed = try w.storage.load(canvasId: "canvas").lastSeq
            try require(committed == 3 || committed == 4, "unexpected journal length \(committed) after replacement at \(delay) ns (in flight: \(outcome.prefix(60)))")
            let retry = try CanvasJSON.parse(Data(try await w.coordinator.apply(commands[3]).utf8))
            try require(retry["firstSeq"]?.integer == 4 && flag(retry["duplicate"]) == (committed == 4), "retry after replacement at \(delay) ns: \(retry.json) (committed before retry: \(committed))")
            let finalJournal = try journal(w), finalHash = try await stateHash(w)
            try require(finalJournal == expectedJournal && finalHash == expectedHash, "replacement at \(delay) ns changed what was committed")
            outcomes.append("\(delay / 1_000_000) ms: \(committed == 4 ? "had committed (retry duplicate)" : "had not committed (retry committed it)")")
        }
        print("FAULTS REPLACEMENT PASS: \(outcomes.joined(separator: "; ")); the old callback was refused each time; one event; control hash each time")
        print("FAULTS PASS: \(commands.count) steps x (before append, after commit, after publication) + recovery + replacement, all equal to the control")
    }
}

// MARK: - Segmented latency, hidden throughput, recovery time, idle behaviour

@MainActor extension CanvasWebKitHarness {
    static func pct(_ xs: [Double], _ p: Double) -> Double { let s = xs.sorted(); return s.isEmpty ? -1 : s[min(s.count - 1, Int((Double(s.count) * p).rounded(.up)) - 1)] }
    static func summary(_ xs: [Double]) -> String { xs.isEmpty ? "n=0" : String(format: "n=%ld p50=%.1f p95=%.1f max=%.1f ms", xs.count, pct(xs, 0.5), pct(xs, 0.95), xs.max()!) }
    /// A document of `nodes` nodes: a root, `nodes / 100 + 1` sections, text leaves, seeded in commands of at most 100 inserts.
    static func seedDocument(_ w: AdapterWorld, nodes: Int) async throws {
        let sections = max(1, nodes / 100), leaves = nodes - 1 - sections
        var ops: [String] = (0..<sections).map { #"{"op":"insert","parentId":"root","beforeId":null,"node":{"id":"section-\#($0)","type":"VStack","props":{},"children":[]}}"# }
        ops += (0..<leaves).map { #"{"op":"insert","parentId":"section-\#($0 % sections)","beforeId":null,"node":{"id":"leaf-\#($0)","type":"text","props":{"text":"Row \#($0)"},"children":[]}}"# }
        var batch = 0
        for start in stride(from: 0, to: ops.count, by: 100) {
            let head = try await headJSON(w)
            let command = #"{"eventId":"seed-\#(batch)","actorId":"p","scopeId":"root","branchId":"\#(head["branchId"]!.text!)","baseRevision":"\#(head["revision"]!.text!)","transactionId":"seed-\#(batch)","operations":[\#(ops[start..<min(start + 100, ops.count)].joined(separator: ","))]}"#
            _ = try await w.coordinator.apply(command); batch += 1
        }
    }
    static let instrument = """
    if (!window.__perf) {
      const P = window.__perf = { applied: 0, appendStart: 0, appendEnd: 0 };
      window.addEventListener('message', e => { if (e.data && e.data.kind === 'preview.applied') P.applied = performance.now(); }, true);
      const h = window.webkit.messageHandlers.canvas, post = h.postMessage;
      h.postMessage = function (m) { let t = performance.now(), r = post.call(h, m);
        if (JSON.parse(m).method === 'append') { P.appendStart = t; r.then(() => { P.appendEnd = performance.now(); }, () => {}); } return r; };
    }
    return 'ok';
    """
    struct Segments { var validate: [Double] = [], commit: [Double] = [], native: [Double] = [], publish: [Double] = [], resolve: [Double] = [], frame: [Double] = [], total: [Double] = [], frames = 0, samples = 0 }
    /// `count` sequential small updates (one text edit of one leaf); each is timed in the page, by segment.
    static func timedUpdates(_ w: AdapterWorld, probe: TimingProbe, count: Int, tag: String, frameWaitMs: Int) async throws -> Segments {
        var out = Segments()
        probe.nativeMs["append"] = []
        let script = """
        const P = window.__perf; const rows = []; let revision = JSON.parse(window.flightdeckCanvas.inspect()).state.revision;
        for (let i = 0; i < n; i++) {
          P.applied = 0; P.appendStart = 0; P.appendEnd = 0;
          const command = { eventId: tag + '-' + i, actorId: 'perf', scopeId: 'leaf-0', branchId: 'main', baseRevision: revision, transactionId: tag + '-' + i, operations: [{ op: 'text', nodeId: 'leaf-0', text: tag + ' ' + i }] };
          const t0 = performance.now();
          const reply = JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify(command)));
          const t4 = performance.now();
          if (reply.refusal) throw new Error(JSON.stringify(reply.refusal));
          revision = reply.revision;
          // wait == 0 asks for no frame and no timer at all: a hidden page's timers are throttled, so a timer would measure WebKit, not the engine.
          const t5 = wait === 0 ? -1 : await new Promise(resolve => { let done = false; requestAnimationFrame(() => { done = true; resolve(performance.now()); }); setTimeout(() => { if (!done) resolve(-1); }, wait); });
          rows.push([t0, P.appendStart, P.appendEnd, P.applied, t4, t5]);
        }
        return JSON.stringify(rows);
        """
        let value = try await w.runtime.view.callAsyncJavaScript(script, arguments: ["n": count, "tag": tag, "wait": frameWaitMs], in: nil, contentWorld: .page)
        guard let text = value as? String, let rows = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[Double]] else { throw Failure(description: "no timing rows") }
        for r in rows {
            let (t0, aS, aE, applied, t4, t5) = (r[0], r[1], r[2], r[3], r[4], r[5])
            out.samples += 1
            out.validate.append(aS - t0); out.commit.append(aE - aS); out.publish.append(applied > 0 ? applied - aE : t4 - aE); out.resolve.append(t4 - (applied > 0 ? applied : aE))
            if t5 >= 0 { out.frames += 1; out.frame.append(t5 - max(applied, aE)); out.total.append(t5 - t0) }
        }
        out.native = probe.nativeMs["append"] ?? []
        return out
    }
    static func report(_ label: String, _ s: Segments) {
        print("PERF \(label): samples=\(s.samples) frames=\(s.frames) (\(s.samples - s.frames) with no frame inside the wait: suspended, not counted as zero)")
        print("PERF \(label)   producer->TS validation (apply -> append posted): \(summary(s.validate))")
        print("PERF \(label)   Swift durable commit, page round trip:            \(summary(s.commit))")
        print("PERF \(label)   Swift durable commit, native handler only:        \(summary(s.native))")
        print("PERF \(label)   TS publication + preview applied:                 \(summary(s.publish))")
        print("PERF \(label)   preview applied -> apply() resolved:              \(summary(s.resolve))")
        print("PERF \(label)   next animation frame after publication:           \(summary(s.frame))")
        print("PERF \(label)   producer -> next frame (visible update, total):   \(summary(s.total))")
    }

    @MainActor static func perf() async throws {
        let args = CommandLine.arguments
        let visible = args.contains("--visible")
        let sizes = (ProcessInfo.processInfo.environment["FD_PERF_NODES"] ?? "60,300,1000").split(separator: ",").compactMap { Int($0) }
        let samples = Int(ProcessInfo.processInfo.environment["FD_PERF_SAMPLES"] ?? "") ?? 40
        print("PERF BEGIN: os \(ProcessInfo.processInfo.operatingSystemVersionString); visible views \(visible ? "measured (real window)" : "not measured in this run"); \(samples) samples per cell; sizes \(sizes)")
        for nodes in sizes {
            let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
            let seeding = Date()
            try await seedDocument(w, nodes: nodes)
            print("PERF SEED nodes=\(nodes): \(Int(Date().timeIntervalSince(seeding) * 1000)) ms to commit the document")
            let probe = TimingProbe.attach(to: w)
            _ = try await js(w.runtime, instrument)
            // Hidden: no window at all, as when the CLI boots the engine for a canvas nobody has open.
            let hidden = try await timedUpdates(w, probe: probe, count: samples, tag: "hidden\(nodes)", frameWaitMs: 250)
            report("nodes=\(nodes) hidden (no window)", hidden)
            if visible {
                w.runtime.show(); try await Task.sleep(nanoseconds: 1_500_000_000)
                try require(w.runtime.isVisible, "the canvas window did not become visible")
                let shown = try await timedUpdates(w, probe: probe, count: samples, tag: "visible\(nodes)", frameWaitMs: 1000)
                report("nodes=\(nodes) visible (window on screen)", shown)
                w.coordinator.closeView(); try await Task.sleep(nanoseconds: 1_000_000_000)
                try require(!w.runtime.isVisible, "closeView left the window visible")
                let closed = try await timedUpdates(w, probe: probe, count: samples, tag: "closed\(nodes)", frameWaitMs: 250)
                report("nodes=\(nodes) hidden (window closed with orderOut)", closed)
                print("PERF VERDICT nodes=\(nodes): visible small-update p95 \(String(format: "%.1f", pct(shown.total, 0.95))) ms against the 100 ms target -> \(pct(shown.total, 0.95) < 100 ? "met" : "MISSED")")
            }
            // Throughput: back-to-back small commits per second with no frame and no timer in the loop, hidden and then visible.
            let burst = 100
            var t = Date(); _ = try await timedUpdates(w, probe: probe, count: burst, tag: "burst-hidden\(nodes)", frameWaitMs: 0)
            var seconds = Date().timeIntervalSince(t)
            print("PERF THROUGHPUT nodes=\(nodes) hidden: \(burst) commits in \(String(format: "%.2f", seconds)) s = \(String(format: "%.1f", Double(burst) / seconds)) commits/s")
            // What a hidden page does to timers: ten 50 ms timers in a row.
            let timers = try await w.runtime.view.callAsyncJavaScript("const out=[];for(let i=0;i<10;i++){const t=performance.now();await new Promise(r=>setTimeout(r,50));out.push(performance.now()-t)}return JSON.stringify(out)", arguments: [:], in: nil, contentWorld: .page) as? String ?? "[]"
            let waits = (try? JSONSerialization.jsonObject(with: Data(timers.utf8)) as? [Double]) ?? []
            print("PERF TIMERS nodes=\(nodes) hidden: ten setTimeout(50 ms) took \(summary(waits)) (a 50 ms timer should take about 50)")
            if visible {
                w.runtime.show(); try await Task.sleep(nanoseconds: 1_500_000_000)
                t = Date(); _ = try await timedUpdates(w, probe: probe, count: burst, tag: "burst-visible\(nodes)", frameWaitMs: 0)
                seconds = Date().timeIntervalSince(t)
                print("PERF THROUGHPUT nodes=\(nodes) visible: \(burst) commits in \(String(format: "%.2f", seconds)) s = \(String(format: "%.1f", Double(burst) / seconds)) commits/s")
                let shownTimers = try await w.runtime.view.callAsyncJavaScript("const out=[];for(let i=0;i<10;i++){const t=performance.now();await new Promise(r=>setTimeout(r,50));out.push(performance.now()-t)}return JSON.stringify(out)", arguments: [:], in: nil, contentWorld: .page) as? String ?? "[]"
                print("PERF TIMERS nodes=\(nodes) visible: ten setTimeout(50 ms) took \(summary((try? JSONSerialization.jsonObject(with: Data(shownTimers.utf8)) as? [Double]) ?? []))")
                w.coordinator.closeView()
            }
        }
        try await recoveryTimes()
        print("PERF PASS: measurements printed above; these are targets, not pass/fail gates")
    }
    /// Time from a lost web process to a ready engine, for documents with real histories.
    @MainActor static func recoveryTimes() async throws {
        let cells = (ProcessInfo.processInfo.environment["FD_RECOVERY_CELLS"] ?? "10x0,60x300,300x150,1000x60").split(separator: ",").compactMap { cell -> (Int, Int)? in
            let p = cell.split(separator: "x").compactMap { Int($0) }; return p.count == 2 ? (p[0], p[1]) : nil }
        for (nodes, events) in cells {
            let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
            try await seedDocument(w, nodes: nodes)
            let script = """
            let revision = JSON.parse(window.flightdeckCanvas.inspect()).state.revision;
            for (let i = 0; i < n; i++) {
              const command = i > 0 && i % 25 === 0 ? { kind: 'checkpoint.create', eventId: 'rc-' + i, actorId: 'p', checkpointId: 'rc-' + i, scopeId: 'root', expectedRevision: revision, label: 'c', parentCheckpointId: null, capture: null }
                : { eventId: 'rc-' + i, actorId: 'p', scopeId: 'leaf-0', branchId: 'main', baseRevision: revision, transactionId: 'rc-' + i, operations: [{ op: 'text', nodeId: 'leaf-0', text: 'v ' + i }] };
              const reply = JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify(command)));
              if (reply.refusal) throw new Error(JSON.stringify(reply.refusal)); revision = reply.revision;
            }
            return 'done';
            """
            let built = Date()
            if events > 0 { _ = try await w.runtime.view.callAsyncJavaScript(script, arguments: ["n": events], in: nil, contentWorld: .page) }
            let seq = try w.storage.load(canvasId: "canvas").lastSeq, snapshots = try w.storage.load(canvasId: "canvas")
            let hash = try await stateHash(w), old = w.coordinator.lease
            var runs: [Double] = []
            for _ in 0..<3 {
                let before = w.coordinator.lease
                let started = Date()
                try await killShell(w); try await waitReady(w, replacing: before, seconds: 120)
                runs.append(Date().timeIntervalSince(started) * 1000)
            }
            try require(try await stateHash(w) == hash, "recovery changed the state hash")
            // Where in a recovery the time goes: when the replacement shell finished loading, and how long after navigation start it was ready.
            let phases = try await js(w.runtime, "const n=performance.getEntriesByType('navigation')[0];return JSON.stringify({loadEventEnd:Math.round(n.loadEventEnd),readyAt:Math.round(performance.now())})")
            print("PERF RECOVERY PHASES nodes=\(nodes) journal=\(seq): replacement shell \(phases) ms after its navigation started (the rest of kill -> ready is the new web process starting)")
            print("PERF RECOVERY nodes=\(nodes) journal=\(seq) events (built in \(Int(Date().timeIntervalSince(built))) s; snapshot through seq \(snapshots.snapshot?.throughSeq ?? 0), tail \(snapshots.events.count) events): kill -> ready \(runs.map { String(format: "%.0f", $0) }.joined(separator: ", ")) ms (3 runs, includes a new web process and the shell's script load; no project compilation); target < 2000 ms -> \(runs.max()! < 2000 ? "met" : "MISSED")")
            _ = old
        }
    }
    /// Does a closed (hidden) canvas keep its engine, and does the stream registry drop an idle producer by itself? Real timers.
    @MainActor static func idle() async throws {
        let seconds = Int(ProcessInfo.processInfo.environment["FD_IDLE_SECONDS"] ?? "") ?? 62
        print("IDLE BEGIN: os \(ProcessInfo.processInfo.operatingSystemVersionString); waits \(seconds) s of real time")
        let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
        try await seedDocument(w, nodes: 40)
        let lease = w.coordinator.lease
        w.coordinator.closeView()
        // A stream with a partial record, then silence.
        func envelope(_ seq: Int, _ body: String) -> String { #"{"v":1,"stream":"idle-1","seq":\#(seq),\#(body)}"# }
        let head = try await headJSON(w)
        let record = #"{"id":"idle-edit","ops":[{"op":"set","id":"leaf-0","props":{"text":"idle"}}]}"#
        _ = head
        let first = try await w.coordinator.stream(envelope(1, #""data":"\#(Data(record.utf8.prefix(20)).base64EncodedString())""#))
        print("IDLE stream opened with a partial record: \(first.prefix(120))")
        try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        let started = Date()
        let after: String
        do { after = try await w.coordinator.stream(envelope(2, #""data":"\#(Data(record.utf8.dropFirst(20)).base64EncodedString())""#)) } catch let error as CanvasControlError { after = "\(error.code): \(error.message)" }
        print("IDLE after \(seconds) s of silence the next chunk was answered in \(Int(Date().timeIntervalSince(started) * 1000)) ms with: \(after.prefix(160))")
        try require(after.contains("stream_unknown"), "the idle stream was not evicted by the registry")
        try require(w.coordinator.lease == lease && w.coordinator.state == .ready, "a closed canvas lost its engine while idle: \(w.coordinator.state.rawValue)")
        let head2 = try await headJSON(w)
        print("IDLE the engine stayed ready and unchanged through \(seconds) s hidden (same lease, seq \(head2["seq"]?.integer ?? -1)); no engine idle eviction exists, the spec says it MAY")
        print("IDLE PASS")
    }
}

// MARK: - Recovery longer than the old 20 s deadline, and recovery that stalls

@MainActor extension CanvasWebKitHarness {
    /// Fix round 1, I1. Boot used to share the command evaluation's fixed 20 s deadline, so a valid journal whose replay needed longer
    /// could never become ready. Recovery is now judged by progress. This builds a real history in a real shell, loses the web
    /// process, and times kill -> ready; the verdict line says whether it crossed the old deadline. Then a recovery whose journal read
    /// is held forever must still fail by the stall deadline (and the next start must recover the same journal).
    @MainActor static func longBoot() async throws {
        let env = ProcessInfo.processInfo.environment
        let nodes = Int(env["FD_LONGBOOT_NODES"] ?? "") ?? 1000, events = Int(env["FD_LONGBOOT_EVENTS"] ?? "") ?? 1500, every = Int(env["FD_LONGBOOT_CHECKPOINT_EVERY"] ?? "") ?? 150
        print("LONGBOOT BEGIN: os \(ProcessInfo.processInfo.operatingSystemVersionString); \(nodes) nodes, \(events) events, a checkpoint every \(every)")
        let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil); defer { w.cleanup() }
        try await seedDocument(w, nodes: nodes)
        let script = """
        let revision = JSON.parse(window.flightdeckCanvas.inspect()).state.revision;
        for (let i = 0; i < n; i++) {
          const command = i > 0 && i % every === 0 ? { kind: 'checkpoint.create', eventId: 'lb-' + i, actorId: 'p', checkpointId: 'lb-' + i, scopeId: 'root', expectedRevision: revision, label: 'c', parentCheckpointId: null, capture: null }
            : { eventId: 'lb-' + i, actorId: 'p', scopeId: 'leaf-0', branchId: 'main', baseRevision: revision, transactionId: 'lb-' + i, operations: [{ op: 'text', nodeId: 'leaf-0', text: 'v ' + i }] };
          const reply = JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify(command)));
          if (reply.refusal) throw new Error(JSON.stringify(reply.refusal)); revision = reply.revision;
        }
        return 'done';
        """
        let built = Date()
        _ = try await w.runtime.view.callAsyncJavaScript(script, arguments: ["n": events, "every": every], in: nil, contentWorld: .page)
        let seq = try w.storage.load(canvasId: "canvas").lastSeq, hash = try await stateHash(w)
        print("LONGBOOT built journal \(seq) events in \(Int(Date().timeIntervalSince(built))) s (real engine commits in the shell)")
        let before = w.coordinator.lease, started = Date()
        try await killShell(w); try await waitReady(w, replacing: before, seconds: 900)
        let elapsed = Date().timeIntervalSince(started) * 1000
        try require(w.coordinator.failure == nil, "the recovered engine reported a failure: \(w.coordinator.failure ?? "")")
        try require(try await stateHash(w) == hash, "recovery changed the state hash")
        let recovery = try await js(w.runtime, "const i=JSON.parse(window.flightdeckCanvas.inspect());return JSON.stringify({recovery:i.recovery,timingsMs:Object.fromEntries(Object.entries(i.recoveryTimings).map(([k,v])=>[k,Math.round(v)]))})")
        print("LONGBOOT RECOVERY \(recovery)")
        // The checkpoints of a sealed snapshot's prefix are verified after ready; how long that takes, measured from ready.
        let verifyStart = Date()
        var pending = -1
        while Date().timeIntervalSince(verifyStart) < 300 {
            pending = Int(try await js(w.runtime, "return String(JSON.parse(window.flightdeckCanvas.inspect()).checkpointsPending)")) ?? -1
            if pending == 0 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        print("LONGBOOT CHECKPOINTS VERIFIED pending=\(pending) \(Int(Date().timeIntervalSince(verifyStart) * 1000)) ms after ready")
        let beyond = elapsed > 20_000
        print("LONGBOOT kill -> ready \(Int(elapsed)) ms for journal \(seq) at \(nodes) nodes (the old fixed deadline was 20000 ms): \(beyond ? "BEYOND the old deadline and still became ready, state hash equal" : "within the old deadline (not a test of it; raise FD_LONGBOOT_EVENTS)")")
        if env["FD_LONGBOOT_REQUIRE_BEYOND"] == "1" { try require(beyond, "recovery finished inside the old deadline, so it did not exercise it") }
        // A recovery that makes no progress is still fatal, by the stall deadline, and the journal is untouched.
        var held = false
        w.runtimeHook = { runtime in let probe = TimingProbe.attach(to: runtime); probe.holdMethod = "events"; probe.onHeld = { held = true } }
        let stalled = w.coordinator.lease, stallStart = Date()
        try await killShell(w)
        let end = Date().addingTimeInterval(60)
        while Date() < end && w.coordinator.state != .failed { try await Task.sleep(nanoseconds: 100_000_000) }
        let stallSeconds = Date().timeIntervalSince(stallStart)
        try require(held && w.coordinator.state == .failed, "a held recovery did not fail (held \(held), state \(w.coordinator.state.rawValue))")
        try require((w.coordinator.failure ?? "").contains("engine_timeout") && (w.coordinator.failure ?? "").contains("no progress"), "unexpected stall failure: \(w.coordinator.failure ?? "")")
        try require(stallSeconds >= 19 && stallSeconds < 45, "the stall deadline fired after \(stallSeconds) s")
        print("LONGBOOT STALL: a recovery with its journal read held failed after \(String(format: "%.1f", stallSeconds)) s of silence: \(w.coordinator.failure ?? "")")
        w.runtimeHook = nil; _ = stalled
        w.coordinator.start(); await w.coordinator.waitForBoot()
        let afterHash = try await stateHash(w), afterSeq = try w.storage.load(canvasId: "canvas").lastSeq
        try require(w.coordinator.state == .ready && afterHash == hash && afterSeq == seq, "the journal did not recover after the stall")
        print("LONGBOOT PASS")
    }
}

// MARK: - The post-replay head snapshot, through the real coordinator and web view

@MainActor extension CanvasWebKitHarness {
    /// Fix round 2, N2. A canvas whose long journal has no sealed snapshot is opened by full replay and never edited. The engine must write (and
    /// native must seal) a snapshot of the head AFTER the coordinator is `.ready`: `afterReady` -> shell `ready()` -> `sealAfterReady`. Before
    /// `.ready` the production `canMutate` predicate refuses every write, so a snapshot at the head with no edit proves the write came after it.
    /// Then the next open must take the sealed path with nothing left to reduce.
    @MainActor static func resealBoot() async throws {
        let events = Int(ProcessInfo.processInfo.environment["FD_RESEAL_EVENTS"] ?? "") ?? 400
        print("RESEALBOOT BEGIN: os \(ProcessInfo.processInfo.operatingSystemVersionString); \(events) events, no sealed snapshot")
        // The journal is written by a storage without a sealer, so every snapshot in it is unsealed (what an existing canvas has).
        setenv("FD_SEAL", "0", 1)
        let first = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil)
        let base = first.base; defer { try? FileManager.default.removeItem(at: base) }
        try await seedDocument(first, nodes: 40)
        let script = """
        let revision = JSON.parse(window.flightdeckCanvas.inspect()).state.revision;
        for (let i = 0; i < n; i++) {
          const command = { eventId: 'rs-' + i, actorId: 'p', scopeId: 'leaf-0', branchId: 'main', baseRevision: revision, transactionId: 'rs-' + i, operations: [{ op: 'text', nodeId: 'leaf-0', text: 'v ' + i }] };
          const reply = JSON.parse(await window.flightdeckCanvas.apply(JSON.stringify(command)));
          if (reply.refusal) throw new Error(JSON.stringify(reply.refusal)); revision = reply.revision;
        }
        return 'done';
        """
        _ = try await first.runtime.view.callAsyncJavaScript(script, arguments: ["n": events], in: nil, contentWorld: .page)
        let seq = try first.storage.load(canvasId: "canvas", header: true).lastSeq, hash = try await stateHash(first)
        try require(try first.storage.load(canvasId: "canvas", header: true).snapshot?.sealed != true, "the journal already has a sealed snapshot")
        first.coordinator.disable()
        // Reopen with the sealing storage (as the app has). Nothing is edited from here on.
        setenv("FD_SEAL", "1", 1)
        let w = try await AdapterWorld.make(store: ConsentToAnything(), prompter: nil, base: base); defer { w.coordinator.disable() }
        let opened = try await js(w.runtime, "return JSON.stringify(JSON.parse(window.flightdeckCanvas.inspect()).recovery)")
        let recovery = try CanvasJSON.parse(Data(opened.utf8))
        try require(recovery["mode"]?.text == "full" && (recovery["reduced"]?.integer ?? 0) >= 128, "the first reopen was not a long full replay: \(opened)")
        print("RESEALBOOT first reopen: \(opened)")
        // The snapshot arrives by itself, after ready, with no event appended for it.
        let end = Date().addingTimeInterval(60)
        var head = try w.storage.load(canvasId: "canvas", header: true)
        while Date() < end, !(head.snapshot?.throughSeq == seq && head.snapshot?.sealed == true) {
            try await Task.sleep(nanoseconds: 100_000_000); head = try w.storage.load(canvasId: "canvas", header: true)
        }
        try require(w.coordinator.state == .ready, "the coordinator is not ready: \(w.coordinator.state.rawValue)")
        try require(head.snapshot?.throughSeq == seq && head.snapshot?.sealed == true, "no sealed snapshot of the head after ready (snapshot \(String(describing: head.snapshot?.throughSeq)), sealed \(String(describing: head.snapshot?.sealed)), head \(seq))")
        try require(head.lastSeq == seq, "an event was appended to carry the snapshot (\(head.lastSeq) vs \(seq))")
        print("RESEALBOOT sealed snapshot of the head \(seq) written after ready, no event appended")
        // The next open starts from it: everything is folded in, nothing is reduced.
        let before = w.coordinator.lease
        try await killShell(w); try await waitReady(w, replacing: before, seconds: 120)
        let again = try await js(w.runtime, "return JSON.stringify(JSON.parse(window.flightdeckCanvas.inspect()).recovery)")
        let next = try CanvasJSON.parse(Data(again.utf8))
        try require(next["mode"]?.text == "snapshot" && next["reduced"]?.integer == 0 && next["absorbed"]?.integer == Int64(seq), "the next open did not take the sealed path: \(again)")
        try require(try await stateHash(w) == hash, "the state changed across the reseal")
        print("RESEALBOOT next open: \(again)")
        print("RESEALBOOT PASS")
    }
}
