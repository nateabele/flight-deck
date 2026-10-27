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
    var readBundledResource: (String) throws -> Data = { _ in throw CanvasStorageError.authority }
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
            let response = try request(json)
            guard response.utf8.count <= Self.maxFrameBytes else { throw CanvasControlError(code: "bridge_limit", message: "Bridge reply exceeds 24 MiB.") }
            replyHandler(response, nil)
        } catch {
            let refusal = CanvasJSON.object([("error", .string((error as? CanvasControlError)?.code ?? "storage_refused")), ("message", .string(String(describing: error)))])
            replyHandler(refusal.json, nil)
        }
    }
    func request(_ json: String) throws -> String {
        try validateAuthority()
        let v = try CanvasJSON.parse(Data(json.utf8), maxBytes: Self.maxFrameBytes)
        guard v["transportVersion"]?.integer == 1, canvasExact(v["canvasId"]?.text, binding.canvasId),
              canvasExact(v["lease"]?["instanceId"]?.text, binding.lease.instanceId),
              canvasExact(v["lease"]?["generation"]?.text, binding.lease.generation), let method = v["method"]?.text,
              let payload = v["payload"] else { throw CanvasStorageError.authority }
        let result: CanvasJSON
        switch method {
        case "load":
            try didLoad()
            return String(decoding: try storage.load(canvasId: binding.canvasId).wireData(), as: UTF8.self)
        case "append":
            guard canMutate() else { throw CanvasControlError.notReady }
            let ack = try storage.append(CanvasAppendRequest(data: payload.data), binding: binding)
            result = try CanvasJSON.parse(JSONEncoder().encode(ack))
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
        case "deliveryStatus":
            guard let id = payload.text, id.utf8.count <= 512 else { throw CanvasStorageError.invalid("message ID") }
            result = .string(try storage.deliveryStatus(id, canvasId: binding.canvasId))
        default: throw CanvasStorageError.invalid("bridge method")
        }
        try validateAuthority()
        return result.json
    }
}
