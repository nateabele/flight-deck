import XCTest
@testable import FlightDeck

@MainActor
final class CanvasBridgeTests: XCTestCase {
    func testMainFrameOriginPathAndRegisteredViewAreAllRequired() {
        func valid(_ main: Bool = true, _ scheme: String = "canvas", _ host: String = "app", _ path: String = "/index.html", _ registered: Bool = true) -> Bool {
            CanvasBridge.validSource(mainFrame: main, scheme: scheme, host: host, path: path, registeredView: registered)
        }
        XCTAssertTrue(valid())
        XCTAssertFalse(valid(false)); XCTAssertFalse(valid(true,"https")); XCTAssertFalse(valid(true,"canvas","evil"))
        XCTAssertFalse(valid(true,"canvas","app","/preview.html")); XCTAssertFalse(valid(true,"canvas","app","/index.html",false))
    }
    func testNavigationAllowsOnlyBundledDocumentsAndTheManagedHTMLSrcdocFrame() {
        func allowed(_ url: String, main: Bool?) -> Bool { CanvasWebView.allowsNavigation(url: URL(string: url), targetIsMainFrame: main) }
        XCTAssertTrue(allowed("canvas://app/index.html", main: true)); XCTAssertTrue(allowed("canvas://app/preview.html", main: false))
        XCTAssertTrue(allowed("about:srcdoc", main: false), "the sandboxed ManagedHTML frame")
        XCTAssertFalse(allowed("about:srcdoc", main: true), "never the shell document itself")
        XCTAssertFalse(allowed("about:srcdoc", main: nil))
        for (url, main) in [("canvas://app/preview.html", true), ("canvas://app/index.html", false), ("canvas://evil/index.html", true), ("https://example.com/", true), ("https://example.com/", false),
                            ("file:///etc/passwd", false), ("about:blank", false), ("about:blank", true), ("data:text/html,x", false), ("javascript:alert(1)", false), ("canvas://app/shell.js", false)] as [(String, Bool?)] {
            XCTAssertFalse(allowed(url, main: main), "\(url) main=\(String(describing: main))")
        }
    }
    func testCapturedLeaseAndVersionPrecedeStorageAndUnicodeKeysRemainLiteral() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let binding = CanvasStorageAuthority(canvasId: "canvas", documentId: "document", sessionId: "session", lease: .init(instanceId:"instance",generation:"generation"))
        let storage = try CanvasStorage(root:root,authority:binding,canRead:{true},canWrite:{true})
        var authorized = true, loads = 0
        let bridge = CanvasBridge(binding:binding,storage:storage,validateAuthority:{if !authorized {throw CanvasStorageError.authority}},didLoad:{loads += 1})
        let wrapper = #"{"transportVersion":1,"canvasId":"canvas","lease":{"instanceId":"instance","generation":"generation"},"method":"load","payload":null}"#
        XCTAssertEqual(try CanvasJSON.parse(Data(bridge.request(wrapper).utf8))["lastSeq"]?.integer,0)
        XCTAssertEqual(loads,1)
        XCTAssertThrowsError(try bridge.request(wrapper.replacingOccurrences(of:"generation\"}",with:"stale\"}")))
        XCTAssertThrowsError(try bridge.request(wrapper.replacingOccurrences(of:"Version\":1",with:"Version\":2")))
        authorized = false; XCTAssertThrowsError(try bridge.request(wrapper)); XCTAssertEqual(loads,1)
        let literal = try CanvasJSON.parse(Data(#"{"é":1,"e\u0301":2}"#.utf8))
        guard case .object(let pairs) = literal else { return XCTFail("not object") }
        XCTAssertEqual(pairs.count,2)
    }
    func testResourceAllowlistRejectsTraversalForeignOriginAndTampering() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        var hashes: [String:String] = [:]
        for name in CanvasResourceHandler.names { let bytes=Data(name.utf8); try bytes.write(to:root.appendingPathComponent(name)); hashes[name]=CanvasBlobStore.hash(bytes) }
        let manifest: [String:Any] = ["version":1,"files":hashes]
        try JSONSerialization.data(withJSONObject:manifest).write(to:root.appendingPathComponent("manifest.json"))
        let handler=try CanvasResourceHandler(root:root)
        XCTAssertEqual(try handler.resource(URL(string:"canvas://app/index.html")!).0,Data("index.html".utf8))
        for path in ["canvas://evil/index.html","canvas://app/../secret","canvas://app/gallery.html","canvas://app/index.html?x=1","https://app/index.html","canvas://app/%2e%2e/index.html"] { XCTAssertThrowsError(try handler.resource(URL(string:path)!)) }
        try Data("tampered".utf8).write(to:root.appendingPathComponent("shell.js"))
        XCTAssertThrowsError(try handler.resource(URL(string:"canvas://app/shell.js")!))
    }
    func testBase64BoundaryDoesNotDoubleSlashHeavyBlobRepliesAndRecoveryCannotWrite() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let binding=CanvasStorageAuthority(canvasId:"canvas",documentId:"document",sessionId:"session",lease:.init(instanceId:"i",generation:"g"))
        let storage=try CanvasStorage(root:root,authority:binding,canRead:{true},canWrite:{true})
        var ready=false
        let bridge=CanvasBridge(binding:binding,storage:storage,validateAuthority:{},didLoad:{},canMutate:{ready})
        let bytes=Data(repeating:255,count:256*1024)
        let encoded=bytes.base64EncodedString()
        func message(_ method:String,_ payload:CanvasJSON) throws -> String {
            CanvasJSON.object([("transportVersion",.number(1)),("canvasId",.string("canvas")),("lease",try CanvasJSON.parse(JSONEncoder().encode(binding.lease))),("method",.string(method)),("payload",payload)]).json
        }
        let put=try message("putBlob",.object([("encoding",.string("base64")),("data",.string(encoded))]))
        XCTAssertThrowsError(try bridge.request(put))
        ready=true
        let hash=try XCTUnwrap(CanvasJSON.parse(Data(bridge.request(put).utf8)).text)
        XCTAssertEqual(hash,CanvasBlobStore.hash(bytes))
        let reply=try bridge.request(message("getBlob",.string(hash)))
        XCTAssertLessThan(reply.utf8.count,encoded.utf8.count+128)
        XCTAssertEqual(try CanvasJSON.parse(Data(reply.utf8))["data"]?.text,encoded)
    }

}
