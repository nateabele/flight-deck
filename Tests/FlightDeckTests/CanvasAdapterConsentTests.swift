import XCTest
@testable import FlightDeck

/// The consent gate without UI: a prompter double answers when the test says so. These are policy tests; the
/// real alert is on the GUI checklist (docs/CANVAS.md), because an agent cannot click it.
@MainActor
final class CanvasAdapterConsentTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-consent-" + UUID().uuidString) }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    @MainActor private final class Prompter: CanvasAdapterPrompting {
        var asked: [(project: String, buildDir: String, hash: String)] = []
        private var waiting: [CheckedContinuation<Bool, Never>] = []
        func confirm(project: String, buildDir: String, bundleHash: String) async -> Bool {
            asked.append((project, buildDir, bundleHash))
            return await withCheckedContinuation { waiting.append($0) }
        }
        func answer(_ allow: Bool) { guard !waiting.isEmpty else { return }; waiting.removeFirst().resume(returning: allow) }
    }
    private let hashA = String(repeating: "a", count: 64), hashB = String(repeating: "b", count: 64)
    private var token = "ctx"
    private func gate(_ prompter: CanvasAdapterPrompting?, canvas: String = "canvas", timeout: TimeInterval = 300, store: CanvasAdapterConsentStoring? = nil, context: (() throws -> String)? = nil) -> CanvasAdapterConsentGate {
        CanvasAdapterConsentGate(canvasId: canvas, store: store ?? CanvasAdapterConsentFile(root: root), prompter: prompter, projectName: { "Orders" }, context: context ?? { self.token }, timeout: timeout)
    }
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testConsentIsStoredPerCanvasAndPerBundleHashAndSurvivesRestart() throws {
        let store = CanvasAdapterConsentFile(root: root)
        XCTAssertFalse(store.isAllowed(canvasId: "one", bundleHash: hashA))
        try store.allow(canvasId: "one", bundleHash: hashA)
        XCTAssertTrue(CanvasAdapterConsentFile(root: root).isAllowed(canvasId: "one", bundleHash: hashA), "a new store instance (a restart) still finds it")
        XCTAssertFalse(store.isAllowed(canvasId: "one", bundleHash: hashB), "a different bundle hash is a different decision")
        XCTAssertFalse(store.isAllowed(canvasId: "two", bundleHash: hashA), "another canvas does not inherit it")
        XCTAssertThrowsError(try store.allow(canvasId: "one", bundleHash: "../../etc"))
        let file = root.appendingPathComponent("one/adapter-consent.json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains(hashA)); XCTAssertFalse(text.contains("dist"), "only hashes are kept, never paths")
    }
    func testAHostileOrGarbledConsentFileGrantsNothing() throws {
        let store = CanvasAdapterConsentFile(root: root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("one"), withIntermediateDirectories: true)
        for body in ["not json", "[]", #"{"v":2,"allowed":["\#(hashA)"]}"#, #"{"v":1,"allowed":["nope", 3]}"#, #"{"v":1}"#] {
            try Data(body.utf8).write(to: root.appendingPathComponent("one/adapter-consent.json"))
            XCTAssertFalse(store.isAllowed(canvasId: "one", bundleHash: hashA), body)
        }
    }
    func testNoPrompterMeansNoConsentAndAMountNeverPrompts() throws {
        let silent = gate(nil)
        XCTAssertThrowsError(try silent.decide(buildDir: "dist", bundleHash: hashA)) { XCTAssertEqual(($0 as? CanvasControlError)?.code, "adapter_consent_required") }
        let prompter = Prompter()
        let remount = gate(prompter)
        XCTAssertEqual(try remount.decide(buildDir: "dist", bundleHash: hashA, prompt: false), .pending, "a crash remount never asks")
        XCTAssertTrue(prompter.asked.isEmpty)
    }
    func testFirstSelectionAsksNamingTheProjectBuildAndHashThenAllowIsRemembered() async throws {
        let prompter = Prompter(), gate = gate(prompter)
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .pending)
        await settle()
        XCTAssertEqual(prompter.asked.count, 1); XCTAssertEqual(prompter.asked.first?.project, "Orders"); XCTAssertEqual(prompter.asked.first?.buildDir, "dist"); XCTAssertEqual(prompter.asked.first?.hash, hashA)
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .pending, "while the user is deciding, asking again does not ask twice")
        await settle(); XCTAssertEqual(prompter.asked.count, 1)
        prompter.answer(true); await settle()
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .allowed); XCTAssertEqual(gate.recorded, 1)
        XCTAssertEqual(try self.gate(Prompter()).decide(buildDir: "dist", bundleHash: hashA), .allowed, "durable across a fresh gate")
    }
    func testANewBundleHashAsksAgain() async throws {
        let prompter = Prompter(), gate = gate(prompter)
        _ = try gate.decide(buildDir: "dist", bundleHash: hashA); await settle(); prompter.answer(true); await settle()
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashB), .pending); await settle()
        XCTAssertEqual(prompter.asked.map(\.hash), [hashA, hashB], "the rebuilt bundle is asked about by its own hash, at the same path")
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .allowed, "the old hash stays allowed")
    }
    func testDenialRunsNothingAndTheNextSelectionAsksAgain() async throws {
        let prompter = Prompter(), gate = gate(prompter)
        _ = try gate.decide(buildDir: "dist", bundleHash: hashA); await settle(); prompter.answer(false); await settle()
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .denied); XCTAssertEqual(gate.recorded, 0)
        XCTAssertFalse(CanvasAdapterConsentFile(root: root).isAllowed(canvasId: "canvas", bundleHash: hashA), "a denial is not recorded as consent")
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .pending, "Cancel is not remembered as a ban: the next selection asks again")
        await settle(); XCTAssertEqual(prompter.asked.count, 2)
    }
    func testNoAnswerBeforeTheTimeoutLeavesTheBuildUnrunAndLateAllowRecordsNothing() async throws {
        let prompter = Prompter(), gate = gate(prompter, timeout: 0.05)
        _ = try gate.decide(buildDir: "dist", bundleHash: hashA)
        try await Task.sleep(nanoseconds: 300_000_000)
        prompter.answer(true); await settle()
        XCTAssertEqual(gate.recorded, 0); XCTAssertEqual(gate.discarded, 1)
        XCTAssertFalse(CanvasAdapterConsentFile(root: root).isAllowed(canvasId: "canvas", bundleHash: hashA))
        XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .pending, "nothing was granted, so it asks again"); await settle()
        XCTAssertEqual(prompter.asked.count, 2)
    }
    func testTeardownDiscardsAnAnswerThatArrivesAfterwards() async throws {
        let prompter = Prompter(), gate = gate(prompter)
        _ = try gate.decide(buildDir: "dist", bundleHash: hashA); await settle()
        gate.cancelAll()
        prompter.answer(true); await settle()
        XCTAssertEqual(gate.recorded, 0); XCTAssertEqual(gate.discarded, 1)
        XCTAssertFalse(CanvasAdapterConsentFile(root: root).isAllowed(canvasId: "canvas", bundleHash: hashA))
    }
    func testAnAnswerAfterTheSituationChangedIsDiscarded() async throws {
        for change in ["lease replaced", "project or tab changed"] {
            token = "ctx"
            let prompter = Prompter(), gate = gate(prompter)
            _ = try gate.decide(buildDir: "dist", bundleHash: hashA); await settle()
            token = change
            prompter.answer(true); await settle()
            XCTAssertEqual(gate.recorded, 0, change); XCTAssertEqual(gate.discarded, 1, change)
            XCTAssertFalse(CanvasAdapterConsentFile(root: root).isAllowed(canvasId: "canvas", bundleHash: hashA), change)
        }
    }
    func testAnAnswerAfterCanvasWasDisabledOrTheLeaseRevokedIsDiscarded() async throws {
        var enabled = true
        let prompter = Prompter()
        let gate = gate(prompter, context: { if !enabled { throw CanvasControlError(code: "revoked_engine", message: "revoked") }; return "ctx" })
        _ = try gate.decide(buildDir: "dist", bundleHash: hashA); await settle()
        enabled = false
        prompter.answer(true); await settle()
        XCTAssertEqual(gate.recorded, 0); XCTAssertEqual(gate.discarded, 1)
        XCTAssertThrowsError(try gate.decide(buildDir: "dist", bundleHash: hashA), "asking while disabled is refused outright")
        XCTAssertFalse(CanvasAdapterConsentFile(root: root).isAllowed(canvasId: "canvas", bundleHash: hashA))
    }
    func testAFailingStoreNeverCountsAsConsent() async throws {
        struct Broken: CanvasAdapterConsentStoring {
            func isAllowed(canvasId: String, bundleHash: String) -> Bool { false }
            func allow(canvasId: String, bundleHash: String) throws { throw CanvasControlError(code: "adapter_consent", message: "disk") }
        }
        let prompter = Prompter(), gate = gate(prompter, store: Broken())
        _ = try gate.decide(buildDir: "dist", bundleHash: hashA); await settle(); prompter.answer(true); await settle()
        XCTAssertEqual(gate.recorded, 0); XCTAssertEqual(try gate.decide(buildDir: "dist", bundleHash: hashA), .pending)
    }
}
