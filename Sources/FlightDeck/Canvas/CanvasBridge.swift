import Foundation
import WebKit

// Only the app's fixed main-frame shell receives this handler. Preview frames have opaque
// sandbox origins and cannot call storage, even if a future catalog gains imported scripts.
@MainActor final class CanvasBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let maxFrameBytes = 24 * 1024 * 1024
    let binding: CanvasStorageAuthority
    let storage: CanvasStorage
    weak var webView: WKWebView?
    var validateAuthority: () throws -> Void
    var didLoad: () throws -> Void
    var canMutate: () -> Bool
    var deliveryIntent: ((CanvasDeliveryDescriptor) async throws -> CanvasDeliveryGrant)?
    var didAppend: ((CanvasAppendRequest) -> Void)?
    /// Any authorized call from the shell. Recovery is judged by progress, so the web view's stall timer is re-armed here.
    var onActivity: (() -> Void)?
    var readBundledResource: (String) throws -> Data = { _ in throw CanvasStorageError.authority }
    /// Read-only project files for TS discovery. Set only for a live engine of an enabled canvas.
    var projectAccess: CanvasProjectAccess?
    /// The isolated project adapter, if this canvas has one. The adapter's content never reaches this bridge:
    /// the shell drives the adapter view through these methods and validates every reply itself.
    var adapterHost: CanvasProjectAdapterHost?
    var adapterRegion: ((CGRect) -> Void)?
    init(binding: CanvasStorageAuthority, storage: CanvasStorage, validateAuthority: @escaping () throws -> Void, didLoad: @escaping () throws -> Void, canMutate: @escaping () -> Bool = { true }) {
        self.binding = binding; self.storage = storage; self.validateAuthority = validateAuthority; self.didLoad = didLoad; self.canMutate = canMutate
    }
    static func validSource(mainFrame: Bool, scheme: String, host: String, path: String, registeredView: Bool, port: Int = 0) -> Bool {
        mainFrame && port == 0 && scheme == "canvas" && host == "app" && path == "/index.html" && registeredView
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        do {
            guard Self.validSource(mainFrame: message.frameInfo.isMainFrame,
                                   scheme: message.frameInfo.securityOrigin.protocol,
                                   host: message.frameInfo.securityOrigin.host,
                                   path: message.frameInfo.request.url?.path ?? "",
                                   registeredView: message.webView === webView, port: message.frameInfo.securityOrigin.port), let json = message.body as? String else {
                throw CanvasControlError(code: "bridge_authority", message: "Only the registered Canvas shell may call the bridge.")
            }
            let value = try validatedRequest(json)
            if value["method"]?.text == "deliveryIntent" {
                guard canMutate(), let mint = deliveryIntent, let payload = value["payload"] else { throw CanvasStorageError.authority }
                let descriptor = try JSONDecoder().decode(CanvasDeliveryDescriptor.self, from: payload.data)
                Task { @MainActor in
                    do {
                        try validateAuthority()
                        let grant = try await mint(descriptor)
                        try validateAuthority()
                        replyHandler(String(decoding: try JSONEncoder().encode(grant), as: UTF8.self), nil)
                    } catch {
                        // An intake canvas with no thread to deliver to says so (`threads_unavailable`), as the panel shows it.
                        let code = (error as? CanvasControlError)?.code ?? "delivery_authority"
                        replyHandler(CanvasJSON.object([("error",.string(code)),("message",.string(String(describing: error)))]).json, nil)
                    }
                }
                return
            }
            if let method = value["method"]?.text, method.hasPrefix("adapter"), let payload = value["payload"] {
                Task { @MainActor in
                    do {
                        try validateAuthority()
                        let reply = try await adapterRequest(method, payload)
                        try validateAuthority()
                        replyHandler(reply, nil)
                    } catch {
                        let code = (error as? CanvasControlError)?.code ?? "adapter_refused"
                        replyHandler(CanvasJSON.object([("error", .string(code)), ("message", .string(String(describing: error)))]).json, nil)
                    }
                }
                return
            }
            let response = try request(json)
            guard response.utf8.count <= Self.maxFrameBytes else { throw CanvasControlError(code: "bridge_limit", message: "Bridge reply exceeds 24 MiB.") }
            replyHandler(response, nil)
        } catch {
            let refusal = CanvasJSON.object([("error", .string((error as? CanvasControlError)?.code ?? "storage_refused")), ("message", .string(String(describing: error)))])
            replyHandler(refusal.json, nil)
        }
    }
    /// Adapter methods. `adapterInfo` answers even when there is no adapter, so the shell can tell whether this
    /// build offers one; every other method needs a ready engine and a host for this canvas.
    func adapterRequest(_ method: String, _ payload: CanvasJSON) async throws -> String {
        // Availability is only a fact about this build, asked once while the engine boots. Everything else needs a ready engine.
        if method == "adapterInfo", canMutate() == false || adapterHost == nil { return CanvasJSON.object([("available", .bool(adapterHost != nil))]).json }
        guard canMutate() else { throw CanvasControlError.notReady }
        guard let host = adapterHost else { throw CanvasControlError(code: "adapter_unavailable", message: "This canvas has no project adapter host.") }
        func infoJSON(_ info: CanvasProjectAdapterHost.Info?) -> String {
            CanvasJSON.object([("available", .bool(true))] + (info.map { [("instanceId", .string($0.instanceId)), ("nonce", .string($0.nonce)), ("buildDir", .string($0.buildDir))] } ?? [])).json
        }
        switch method {
        case "adapterInfo": return infoJSON(host.info)
        case "adapterCurrent": return infoJSON(try await host.currentInfo())
        case "adapterMount":
            guard let dir = payload["buildDir"]?.text, dir.utf8.count <= 1024 else { throw CanvasControlError(code: "adapter_request", message: "adapterMount needs a buildDir.") }
            let pin = try CanvasAdapterPin.parse(hash: payload["bundleHash"]?.text, files: payload["files"])
            return infoJSON(try await host.mount(buildDir: dir, pin: pin))
        case "adapterCall":
            guard let envelope = payload.text else { throw CanvasControlError(code: "adapter_request", message: "adapterCall needs an envelope string.") }
            return CanvasJSON.string(try await host.call(envelope)).json
        case "adapterDispose": host.dispose(); return CanvasJSON.object([]).json
        case "adapterRegion":
            guard case .number(let x)? = payload["x"], case .number(let y)? = payload["y"], case .number(let w)? = payload["width"], case .number(let h)? = payload["height"],
                  [x, y, w, h].allSatisfy({ $0.isFinite && abs($0) < 100_000 }), w >= 0, h >= 0 else { throw CanvasControlError(code: "adapter_request", message: "adapterRegion needs a finite rectangle.") }
            let rect = CGRect(x: x, y: y, width: w, height: h)
            host.region(rect); adapterRegion?(rect); return CanvasJSON.object([]).json
        default: throw CanvasControlError(code: "adapter_request", message: "Unknown adapter method.")
        }
    }
    private func validatedRequest(_ json: String) throws -> CanvasJSON {
        try validateAuthority()
        let v = try CanvasJSON.parse(Data(json.utf8), maxBytes: Self.maxFrameBytes)
        guard v["transportVersion"]?.integer == 1, canvasExact(v["canvasId"]?.text, binding.canvasId),
              canvasExact(v["lease"]?["instanceId"]?.text, binding.lease.instanceId),
              canvasExact(v["lease"]?["generation"]?.text, binding.lease.generation), v["method"]?.text != nil,
              v["payload"] != nil else { throw CanvasStorageError.authority }
        return v
    }
    func request(_ json: String) throws -> String {
        let v = try validatedRequest(json)
        let method = v["method"]!.text!, payload = v["payload"]!
        onActivity?()
        let result: CanvasJSON
        switch method {
        case "load":
            try didLoad()
            // The shell asks for the header only and pages the journal itself; a bare load keeps the whole-bundle reply.
            return String(decoding: try storage.load(canvasId: binding.canvasId, header: payload["header"] != nil).wireData(), as: UTF8.self)
        case "events":
            // A bounded recovery page. The authority check above and below is the cancellation point between batches.
            guard let after = payload["after"]?.integer, let limit = payload["limit"]?.integer else { throw CanvasStorageError.invalid("event page") }
            let page = try storage.events(canvasId: binding.canvasId, after: after, limit: Int(limit))
            result = .object([("events", .array(try page.map { .object([("seq", .number(Double($0.seq))), ("body", try CanvasJSON.parse($0.body))]) }))])
        case "recoveryProgress":
            guard let seq = payload.integer, seq >= 0 else { throw CanvasStorageError.invalid("progress") }
            result = .number(Double(seq))
        case "append":
            guard canMutate() else { throw CanvasControlError.notReady }
            let append = try CanvasAppendRequest(data: payload.data)
            let ack = try storage.append(append, binding: binding)
            // Storage has committed event + descriptor + authorization before any drain.
            didAppend?(append)
            result = try CanvasJSON.parse(JSONEncoder().encode(ack))
        case "recordSnapshot":
            // A snapshot of the head, no event: the same reference an append carries, the same authorization, sealed the same way.
            guard canMutate() else { throw CanvasControlError.notReady }
            guard case .object(let fields) = payload, Set(fields.map { $0.0 }) == Set(["throughSeq", "ref"]), let through = payload["throughSeq"]?.integer, let ref = payload["ref"] else { throw CanvasStorageError.invalid("snapshot record") }
            let snapshot = try JSONDecoder().decode(CanvasSnapshotRef.self, from: ref.data)
            try storage.recordSnapshot(snapshot, through: through, binding: binding)
            result = .object([])
        case "putBlob":
            guard canMutate() else { throw CanvasControlError.notReady }
            guard payload["encoding"]?.text == "base64", let encoded = payload["data"]?.text,
                  encoded.utf8.count <= 22_369_624, let bytes = Data(base64Encoded: encoded), bytes.count <= 16 * 1024 * 1024 else { throw CanvasStorageError.invalid("blob codec/bounds") }
            result = .string(try storage.putBlob(bytes, binding: binding))
        case "getBlob":
            guard let hash = payload.text else { throw CanvasStorageError.invalid("blob hash") }
            result = .object([("encoding", .string("base64")), ("data", .string(try storage.getBlob(hash, canvasId: binding.canvasId).base64EncodedString()))])
        case "bundledResource":
            guard let name = payload.text, CanvasResourceHandler.names.contains(name) else { throw CanvasStorageError.authority }
            // Fixed signed bytes only. No producer paths, document semantics or filesystem API.
            let bytes = try readBundledResource(name)
            guard bytes.count <= 16 * 1024 * 1024 else { throw CanvasStorageError.invalid("resource bounds") }
            result = .object([("encoding", .string("base64")), ("data", .string(bytes.base64EncodedString()))])
        case "projectList", "projectRead":
            // Bounded, read-only, originating project only. Native never interprets the bytes.
            guard canMutate(), let access = projectAccess else { throw CanvasControlError(code: "project_unavailable", message: "Project files are not available to this canvas.") }
            guard let path = payload.text else { throw CanvasStorageError.invalid("project path") }
            if method == "projectList" {
                result = .object([("entries", .array(try access.list(path).map { .object([("name", .string($0.name)), ("kind", .string($0.kind)), ("size", .number(Double($0.size))), ("modified", .number(Double($0.modified)))]) }))])
            } else {
                let bytes = try access.read(path)
                result = .object([("encoding", .string("base64")), ("data", .string(bytes.base64EncodedString()))])
            }
        case "deliveryStatus":
            guard let id = payload.text, id.utf8.count <= 512 else { throw CanvasStorageError.invalid("message ID") }
            result = .string(try storage.deliveryStatus(id, canvasId: binding.canvasId))
        default: throw CanvasStorageError.invalid("bridge method")
        }
        try validateAuthority()
        return result.json
    }
}
