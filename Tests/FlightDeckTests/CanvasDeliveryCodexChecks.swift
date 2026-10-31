import Foundation
#if canImport(FlightDeck)
@testable import FlightDeck
#endif

@MainActor enum CanvasDeliveryCodexChecks {
    final class Transport: CodexTransport {
        var onLine: ((String) -> Void)?
        var calls: [String] = []
        var onRead: (() -> Void)?
        var onInject: (() -> Void)?
        var status = "idle"
        var failWake = true
        var failRead = false
        var failInject = false
        func send(_ line: String) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let method = object["method"] as? String, let id = object["id"] as? Int else { return }
            calls.append(method)
            if method == "thread/read" {
                onRead?()
                if failRead { onLine?(#"{"id":\#(id),"error":{"code":-32000,"message":"thread read failed"}}"#); return }
                onLine?(#"{"id":\#(id),"result":{"thread":{"status":{"type":"\#(status)"}}}}"#)
            } else if method == "turn/start" && failWake { onLine?(#"{"id":\#(id),"error":{"code":-32000,"message":"wake acknowledgment lost"}}"#) }
            else if method == "thread/inject_items" && failInject { onInject?(); onLine?(#"{"id":\#(id),"error":{"code":-32000,"message":"inject failed"}}"#) }
            else { if method == "thread/inject_items" { onInject?() }; onLine?(#"{"id":\#(id),"result":{}}"#) }
        }
    }
    final class Channel: CanvasDeliveryChannel {
        var inbox: CodexPeerInbox
        let permitted: () -> Bool
        init(_ transport: Transport, permitted: @escaping () -> Bool) {
            inbox = CodexPeerInbox(rpc: CodexRPC(transport: transport), thread: UUID(), rollout: nil)
            inbox.pollInterval = .milliseconds(1); self.permitted = permitted
        }
        func destination(sessionId: String) async -> CanvasDeliveryDestination { .init(generation: "conversation-one", availability: .ready) }
        func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome {
            try await inbox.deliverCanvas(id: receiverId, text: String(decoding: context, as: UTF8.self), permitted: permitted)
        }
    }
    static func fixture() throws -> (CanvasDeliveryChecks.Fixture, Transport) {
        let f = try CanvasDeliveryChecks.Fixture(), transport = Transport()
        f.worker = CanvasDelivery(channel: Channel(transport, permitted: { [weak f] in f?.enabled == true }), enabled: { [weak f] in f?.enabled == true })
        f.storage = try f.open(); return (f, transport)
    }
    static func wakeFailure() async throws {
        let (f, t) = try fixture(); let grant = try await f.grant(); try f.commit(grant); await f.drain()
        try CanvasDeliveryChecks.require(t.calls == ["thread/read", "thread/inject_items", "turn/start"] && (try f.status()) == "uncertain", "injection succeeded but wake failure was not uncertain")
        await f.drain(); f.storage = try f.open(); await f.drain(); try CanvasDeliveryChecks.require(t.calls.count == 3, "partial handoff was retried")
    }
    static func revokeBeforeInjection() async throws {
        let (f, t) = try fixture(); t.onRead = { [weak f] in f?.enabled = false }
        let grant = try await f.grant(); try f.commit(grant); await f.drain()
        try CanvasDeliveryChecks.require(t.calls == ["thread/read"], "revocation during readiness allowed injection/wake")
        try CanvasDeliveryChecks.require(try f.status() == "failed", "pre-handoff revocation claimed acceptance")
    }
    static func revokeAfterInjection() async throws {
        let (f, t) = try fixture(); t.onInject = { [weak f] in f?.enabled = false }
        let grant = try await f.grant(); try f.commit(grant); await f.drain()
        try CanvasDeliveryChecks.require(t.calls == ["thread/read", "thread/inject_items"], "revocation after injection allowed wake")
        try CanvasDeliveryChecks.require(try f.status() == "uncertain", "post-injection revocation lost possible handoff")
    }
    static func revokedFollowUp() async throws {
        let (f, t) = try fixture(); t.status = "active"; t.failWake = false
        t.onRead = { [weak f, weak t] in if let t, t.calls.filter({ $0 == "thread/read" }).count > 1 { f?.enabled = false; t.status = "idle" } }
        let grant = try await f.grant(); try f.commit(grant); await f.drain()
        for _ in 0..<100 { if !f.enabled { break }; try await Task.sleep(nanoseconds: 1_000_000) }
        try await Task.sleep(nanoseconds: 40_000_000)
        try CanvasDeliveryChecks.require(t.calls == ["thread/read", "thread/inject_items", "thread/read"], "disabled follow-up kept polling or woke/reinjected")
    }
    static func statusReadFailureIsNotHandedOff() async throws {
        let (f, t) = try fixture(); t.failRead = true
        let grant = try await f.grant(); try f.commit(grant); await f.drain()
        try CanvasDeliveryChecks.require(t.calls == ["thread/read"], "injected after a failed status read")
        try CanvasDeliveryChecks.require(try f.status() == "failed", "pre-handoff read failure was recorded uncertain")
    }
    static func injectFailureIsUncertain() async throws {
        let (f, t) = try fixture(); t.failInject = true
        let grant = try await f.grant(); try f.commit(grant); await f.drain()
        try CanvasDeliveryChecks.require(try f.status() == "uncertain", "failed inject call was not uncertain")
    }
    static let scenarios: [(String, @MainActor () async throws -> Void)] = [("codexWakeFailure", wakeFailure), ("revokeBeforeInjection", revokeBeforeInjection), ("revokeAfterInjection", revokeAfterInjection), ("revokedFollowUp", revokedFollowUp), ("statusReadFailureIsNotHandedOff", statusReadFailureIsNotHandedOff), ("injectFailureIsUncertain", injectFailureIsUncertain)]
}
