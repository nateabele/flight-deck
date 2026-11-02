import CryptoKit
import Foundation

/// A headless stand-in for the web view's transport, for Node tests of the production TypeScript engine.
///
/// It owns the REAL native pieces a canvas uses: `CanvasStorage` (SQLite journal, blob store, authority, lease and
/// reference checks) behind the REAL `CanvasBridge.request` (frame validation, method routing, bounds). Only the
/// WKScriptMessage hop is replaced by one JSON line per message on stdin/stdout. No window, no WebKit view, no app launch.
///
///   request  {"id":1,"op":"open","root":"/dir","canvasId":..,"documentId":..,"sessionId":..,"instanceId":..,"generation":..}
///            {"id":2,"op":"bridge","message":"<transport JSON the shell would post>"}
///            {"id":3,"op":"stats"} | {"id":4,"op":"lease","instanceId":..,"generation":..} | {"id":5,"op":"export"}
///   response {"id":2,"ok":"<reply string>"} or {"id":2,"error":{"code":..,"message":..}}
@main @MainActor struct CanvasNativeHost {
    static func main() {
        var storage: CanvasStorage?
        var bridge: CanvasBridge?
        var binding: CanvasStorageAuthority?
        func reply(_ id: Int64, _ fields: [(String, CanvasJSON)]) {
            let line = CanvasJSON.object([("id", .number(Double(id)))] + fields).json
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }
        while let line = readLine(strippingNewline: true) {
            guard let request = try? CanvasJSON.parse(Data(line.utf8), maxBytes: 64 * 1024 * 1024), let id = request["id"]?.integer, let op = request["op"]?.text else { continue }
            do {
                switch op {
                case "open":
                    let lease = CanvasEngineLease(instanceId: request["instanceId"]!.text!, generation: request["generation"]!.text!)
                    let authority = CanvasStorageAuthority(canvasId: request["canvasId"]!.text!, documentId: request["documentId"]!.text!, sessionId: request["sessionId"]!.text!, lease: lease)
                    let root = URL(fileURLWithPath: request["root"]!.text!)
                    let store = try CanvasStorage(root: root, authority: authority, canRead: { true }, canWrite: { true }, sealer: CanvasSnapshotSealer(keyURL: root.appendingPathComponent(".snapshot-seal-key")))
                    storage = store; binding = authority
                    bridge = CanvasBridge(binding: authority, storage: store, validateAuthority: {}, didLoad: {})
                    reply(id, [("ok", .string("open"))])
                case "bridge":
                    guard let bridge else { throw CanvasStorageError.invalid("not open") }
                    reply(id, [("ok", .string(try bridge.request(request["message"]!.text!)))])
                case "lease":
                    guard let storage, let binding else { throw CanvasStorageError.invalid("not open") }
                    let lease = CanvasEngineLease(instanceId: request["instanceId"]!.text!, generation: request["generation"]!.text!)
                    storage.replaceLease(lease)
                    self_binding(&bridge, binding, storage, lease)
                    reply(id, [("ok", .string("lease"))])
                case "stats":
                    guard let storage else { throw CanvasStorageError.invalid("not open") }
                    let all = try storage.load(canvasId: binding!.canvasId, fullReplay: true), header = try storage.load(canvasId: binding!.canvasId, header: true)
                    reply(id, [("ok", .string(CanvasJSON.object([("lastSeq", .number(Double(all.lastSeq))), ("events", .number(Double(all.events.count))), ("snapshot", header.snapshot.map { .number(Double($0.throughSeq)) } ?? .null)]).json))])
                case "export":
                    guard let storage else { throw CanvasStorageError.invalid("not open") }
                    let data = try storage.export(canvasId: binding!.canvasId)
                    if let path = request["path"]?.text { try data.write(to: URL(fileURLWithPath: path)) }
                    reply(id, [("ok", .string(CanvasJSON.object([("bytes", .number(Double(data.count))), ("sha256", .string(CanvasBlobStore.hash(data)))]).json))])
                case "archive":
                    // The streaming exporter the control socket's `export --out` uses, to a file, with the digest of what it wrote.
                    guard let storage else { throw CanvasStorageError.invalid("not open") }
                    let path = request["path"]!.text!
                    FileManager.default.createFile(atPath: path, contents: nil)
                    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                    var hasher = SHA256(), total = 0
                    let info = try storage.exportArchive(canvasId: binding!.canvasId) { chunk in try handle.write(contentsOf: chunk); hasher.update(data: chunk); total += chunk.count }
                    try handle.close()
                    reply(id, [("ok", .string(CanvasJSON.object([("bytes", .number(Double(total))), ("sha256", .string(hasher.finalize().map { String(format: "%02x", $0) }.joined())), ("lastSeq", .number(Double(info.lastSeq))), ("events", .number(Double(info.events))), ("blobs", .number(Double(info.blobs)))]).json))])
                default: throw CanvasStorageError.invalid("op")
                }
            } catch {
                reply(id, [("error", .object([("code", .string((error as? CanvasControlError)?.code ?? "storage_refused")), ("message", .string(String(describing: error)))]))])
            }
        }
    }
    /// Re-bind the bridge to a new lease the way the coordinator does for a replacement engine.
    static func self_binding(_ bridge: inout CanvasBridge?, _ old: CanvasStorageAuthority, _ storage: CanvasStorage, _ lease: CanvasEngineLease) {
        bridge = CanvasBridge(binding: CanvasStorageAuthority(canvasId: old.canvasId, documentId: old.documentId, sessionId: old.sessionId, lease: lease), storage: storage, validateAuthority: {}, didLoad: {})
    }
}
