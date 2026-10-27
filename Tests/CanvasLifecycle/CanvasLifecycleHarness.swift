import Foundation

// Foundation-only mutation harness: no AppKit, windows, preferences, agents, or live state.
@main struct CanvasLifecycleHarness {
    @MainActor final class Runtime: CanvasEngineRuntime {
        var bootWork: (() throws -> Void)?
        var submits = 0
        func boot() async throws { try bootWork?() }
        func submit(_ command: String) async throws -> String { submits += 1; return "ack" }
        func show() {}; func closeView() {}; func stop() {}
    }
    @MainActor static func main() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        var failed:[String]=[];var checks=0
        func check(_ result:Bool,_ name:String){checks += 1;if !result {failed.append(name)}}
        let storage=try CanvasStorage(root:root,authority:.init(canvasId:"canvas",documentId:"document",sessionId:"session",lease:.init(instanceId:"unused",generation:"zero")),canRead:{true},canWrite:{true})
        let invalid=Runtime()
        let notValidated=CanvasEngineCoordinator(storage:storage,enabled:{true}){_ in invalid}
        do {_=try await notValidated.apply("{}");check(false,"recovering mutation queued")}catch{check(true,"recovering mutation refused")}
        await notValidated.waitForBoot()
        check(notValidated.state == .failed,"ready before validated replay")
        check(invalid.submits == 0,"recovering engine received mutation")
        var c:CanvasEngineCoordinator!
        c=CanvasEngineCoordinator(storage:storage,enabled:{true}){lease in let r=Runtime();r.bootWork={try c.replaying(lease)};return r}
        c.start();await c.waitForBoot();let old=c.lease!
        c.processLost(old);await c.waitForBoot()
        do {try c.check(old);check(false,"revoked lease authorized")}catch{check(true,"revoked lease refused")}
        c.disable()
        do {try c.check(old);check(false,"disabled callback authorized")}catch{check(true,"disabled callback refused")}
        check(c.state == .disabled,"disable lifecycle")
        print("Lifecycle: \(checks) checks executed, \(failed.count) failures: \(failed.joined(separator:", "))")
        if !failed.isEmpty {exit(1)}
    }
}
