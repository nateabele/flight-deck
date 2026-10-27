import XCTest
@testable import FlightDeck
final class CanvasStorageTests: XCTestCase {
    func testCanonicalPreservesDistinctUnicodeKeys() throws {
        let json = try CanvasJSON.parse(Data(#"{"é":3,"e\u0301":4}"#.utf8))
        XCTAssertEqual(json.canonical, "o2:s2:00650301d4010000000000000s1:00e9d4008000000000000")
    }
}
extension CanvasStorageTests {
    private var binding: CanvasStorageAuthority { .init(canvasId:"canvas-a",documentId:"document-a",sessionId:"session-a",lease:.init(instanceId:"engine-a",generation:"1")) }
    private func fixture(_ name: String) throws -> Data {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf:root.appendingPathComponent("Resources/Canvas/test/fixtures/\(name).json"))
    }
    private func request(_ id:String="event-a", seq:Int64=0, refs:[String]=[], deliveries:String="[]", snapshot:String="null") throws -> CanvasAppendRequest {
        let command = #"{"eventId":""# + id + #"","value":1}"#
        let hash = try CanvasJSON.parse(Data(command.utf8)).hash
        let refsJSON = String(data:try JSONEncoder().encode(refs),encoding:.utf8)!
        return try CanvasAppendRequest(data:Data("""
        {"canvasId":"canvas-a","lease":{"instanceId":"engine-a","generation":"1"},"requestId":"\(id)","command":\(command),"requestHash":"\(hash)","expectedSeq":\(seq),"events":[{"body":{"schemaVersion":1,"canvasId":"canvas-a","documentId":"document-a","sessionId":"session-a","eventId":"\(id)","actorId":"actor-a","scopeId":"root","branchId":"main","baseRevision":"r0","revision":"r0","transactionId":"tx","kind":"diagnostic","payload":{}}}],"snapshot":\(snapshot),"blobRefs":\(refsJSON),"deliveries":\(deliveries)}
        """.utf8))
    }
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("canvas-storage-"+UUID().uuidString) }
    func testNativeFixturesAndCanonicalVectors() throws {
        let request = try CanvasAppendRequest(data:fixture("native-append-v1"))
        XCTAssertEqual(request.command.hash,request.requestHash)
        // Extract each raw value with the lossless parser; Foundation would merge equivalent keys.
        // The lone-surrogate vector is an explicit native refusal, never replacement text.
        let raw = String(decoding:try fixture("canonical-v1"),as:UTF8.self)
        let safe = raw.replacingOccurrences(of:#""\ud800""#,with:"null")
        let vectors = try XCTUnwrap(CanvasJSON.parse(Data(safe.utf8))["vectors"]?.list)
        for v in vectors where v["name"]?.text != "lone-surrogate" {
            let value=try XCTUnwrap(v["value"]);XCTAssertEqual(value.canonical,v["canonical"]?.text);XCTAssertEqual(value.hash,v["sha256"]?.text)
        }
        XCTAssertThrowsError(try CanvasJSON.parse(Data(#""\ud800""#.utf8)))
        XCTAssertThrowsError(try CanvasJSON.parse(Data(#"{"a":1,"\u0061":2}"#.utf8)))
        XCTAssertThrowsError(try CanvasJSON.parse(Data("[1e999]".utf8)))
        XCTAssertThrowsError(try CanvasJSON.parse(Data((String(repeating:"[",count:66)+"0"+String(repeating:"]",count:66)).utf8)))
    }
    func testDedupBeforeCASAndAuthorizationBeforeDedup() throws {
        let url=root();defer{try? FileManager.default.removeItem(at:url)};var enabled=true
        let store=try CanvasStorage(root:url,authority:binding,canRead:{true},canWrite:{enabled})
        let a=try request();let ack=try store.append(a,binding:binding);XCTAssertEqual(ack.firstSeq,1)
        _ = try store.append(request("comment",seq:1),binding:binding);_ = try store.append(request("event-b",seq:2),binding:binding)
        XCTAssertEqual(try store.append(a,binding:binding),CanvasCommitAck(firstSeq:1,lastSeq:1,duplicate:true))
        XCTAssertThrowsError(try store.append(request("new-stale"),binding:binding))
        enabled=false;XCTAssertThrowsError(try store.append(a,binding:binding));XCTAssertEqual(try store.load(canvasId:"canvas-a").lastSeq,3);XCTAssertFalse(try store.export(canvasId:"canvas-a").isEmpty)
        enabled=true;store.replaceLease(.init(instanceId:"replacement",generation:"2"));XCTAssertThrowsError(try store.append(a,binding:binding))
        let reopened=try CanvasStorage(root:url,authority:binding,canRead:{true},canWrite:{true});XCTAssertTrue(try reopened.append(a,binding:binding).duplicate)
    }
    func testTransactionRollbackOutboxReceiptsAndMissingBlob() throws {
        let url=root();defer{try? FileManager.default.removeItem(at:url)}
        let store=try CanvasStorage(root:url,authority:binding,canRead:{true},canWrite:{true},authorizeDelivery:{$0.destinationSessionId=="session-a"})
        XCTAssertThrowsError(try store.append(request(refs:[String(repeating:"0",count:64)]),binding:binding));XCTAssertEqual(try store.load(canvasId:"canvas-a").lastSeq,0)
        let hash=try store.putBlob(Data("context".utf8),binding:binding)
        let deliveries="""
        [{"messageId":"m1","destinationSessionId":"session-a","action":"send-comments","contextHash":"\(hash)"}]
        """
        let r=try request(deliveries:deliveries,snapshot:"{\"hash\":\"\(hash)\",\"engineVersion\":\"canvas-engine-1\",\"schemaVersion\":1}")
        store.beforeCommit={throw CanvasStorageError.invalid("disk-full")};XCTAssertThrowsError(try store.append(r,binding:binding));XCTAssertEqual(try store.load(canvasId:"canvas-a").lastSeq,0);XCTAssertTrue(try store.pendingDeliveries(binding:binding).isEmpty)
        store.beforeCommit=nil;_ = try store.append(r,binding:binding);XCTAssertEqual(try store.pendingDeliveries(binding:binding).count,1)
        try store.recordDelivery("m1",status:"delivered",binding:binding);XCTAssertEqual(try store.deliveryStatus("m1",canvasId:"canvas-a"),"delivered");XCTAssertEqual(try store.load(canvasId:"canvas-a").lastSeq,1)
        XCTAssertEqual(try store.load(canvasId:"canvas-a").snapshot?.throughSeq,1);XCTAssertEqual(try store.load(canvasId:"canvas-a",fullReplay:true).events.count,1)
        let export=try CanvasJSON.parse(store.export(canvasId:"canvas-a"));XCTAssertEqual(export["requests"]?.list?.count,1);XCTAssertNotNil(export["blobs"]?[hash])
    }
    func testBlobCorruptionTraversalAndSymlinksRefuse() throws {
        let url=root();defer{try? FileManager.default.removeItem(at:url)}
        let store=try CanvasStorage(root:url,authority:binding,canRead:{true},canWrite:{true});let bytes=Data("durable".utf8);let hash=try store.putBlob(bytes,binding:binding)
        XCTAssertEqual(try store.getBlob(hash,canvasId:"canvas-a"),bytes);XCTAssertThrowsError(try store.getBlob("../escape",canvasId:"canvas-a"));XCTAssertThrowsError(try store.getBlob(hash,canvasId:"other"))
        let path=url.appendingPathComponent("blobs/"+hash);try Data("wrong".utf8).write(to:path);XCTAssertThrowsError(try store.getBlob(hash,canvasId:"canvas-a"));XCTAssertThrowsError(try store.append(request(refs:[hash]),binding:binding))
        try FileManager.default.removeItem(at:path);try FileManager.default.createSymbolicLink(at:path,withDestinationURL:URL(fileURLWithPath:"/etc/hosts"));XCTAssertThrowsError(try store.getBlob(hash,canvasId:"canvas-a"))
    }
}
extension CanvasStorageTests {
    func testEnvelopeAuthorityFingerprintAndBoundsRefuseBeforeCommit() throws {
        let url=root();defer{try? FileManager.default.removeItem(at:url)}
        let store=try CanvasStorage(root:url,authority:binding,canRead:{true},canWrite:{true})
        let original=try fixture("native-append-v1"); let r=try CanvasAppendRequest(data:original)
        _ = try store.append(r,binding:binding)
        let text=String(decoding:original,as:UTF8.self)
        let changed=text.replacingOccurrences(of:"\"constructor\": 2",with:"\"constructor\": 7")
        XCTAssertThrowsError(try store.append(CanvasAppendRequest(data:Data(changed.utf8)),binding:binding))
        let altered=try CanvasJSON.parse(Data(changed.utf8))["command"]!.hash
        let changedHash=changed.replacingOccurrences(of:r.requestHash,with:altered)
        XCTAssertThrowsError(try store.append(CanvasAppendRequest(data:Data(changedHash.utf8)),binding:binding))
        XCTAssertThrowsError(try store.append(r,binding:.init(canvasId:"foreign",documentId:binding.documentId,sessionId:binding.sessionId,lease:binding.lease)))
        XCTAssertThrowsError(try CanvasAppendRequest(data:Data(text.replacingOccurrences(of:"\"expectedSeq\": 0",with:"\"expectedSeq\": 9007199254740992").utf8)))
        XCTAssertThrowsError(try CanvasAppendRequest(data:Data(text.replacingOccurrences(of:"\"snapshot\": null",with:"\"snapshot\": {\"hash\":\"x\",\"engineVersion\":\"v\",\"schemaVersion\":2}").utf8)))
        XCTAssertEqual(try store.load(canvasId:"canvas-a").lastSeq,1)
    }
}
extension CanvasStorageTests {
    func testRecoveryWirePreservesOpaqueEventBody() throws {
        let url=root();defer{try? FileManager.default.removeItem(at:url)}
        let store=try CanvasStorage(root:url,authority:binding,canRead:{true},canWrite:{true})
        _ = try store.append(CanvasAppendRequest(data:fixture("native-append-v1")),binding:binding)
        let actual=try CanvasJSON.parse(store.load(canvasId:"canvas-a").wireData())
        XCTAssertEqual(actual.canonical,try CanvasJSON.parse(fixture("native-recovery-v1")).canonical)
    }
}

extension CanvasStorageTests {
    private func withPopulatedUnicodeIdentity(_ check: (URL, CanvasStorageAuthority) throws -> Void) throws {
        let url = root()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = CanvasStorageAuthority(
            canvasId: "canvas-\u{e9}", documentId: "document-\u{e9}", sessionId: "session-\u{e9}",
            lease: binding.lease)
        do {
            let store = try CanvasStorage(root: url, authority: original, canRead: { true }, canWrite: { true })
            let source = String(decoding: try fixture("native-append-v1"), as: UTF8.self)
                .replacingOccurrences(of: "canvas-a", with: original.canvasId)
                .replacingOccurrences(of: "document-a", with: original.documentId)
                .replacingOccurrences(of: "session-a", with: original.sessionId)
            let ack = try store.append(CanvasAppendRequest(data: Data(source.utf8)), binding: original)
            XCTAssertEqual(ack.lastSeq, 1)
        }
        try check(url, original)
    }

    private func assertReopenRefusesDistinctIdentity(field: Int) throws {
        try withPopulatedUnicodeIdentity { url, original in
            var ids = [original.canvasId, original.documentId, original.sessionId]
            let stored = ids[field]
            ids[field] = stored.replacingOccurrences(of: "\u{e9}", with: "e\u{301}")
            XCTAssertEqual(stored, ids[field]) // Prove ordinary Swift equality cannot authorize this reopen.
            XCTAssertFalse(canvasExact(stored, ids[field]))
            let changed = CanvasStorageAuthority(canvasId: ids[0], documentId: ids[1], sessionId: ids[2], lease: original.lease)
            XCTAssertThrowsError(try CanvasStorage(root: url, authority: changed, canRead: { true }, canWrite: { true })) { error in
                guard case CanvasStorageError.authority = error else {
                    return XCTFail("expected persisted identity refusal, got \(error)")
                }
            }
            let exact = try CanvasStorage(root: url, authority: original, canRead: { true }, canWrite: { true })
            XCTAssertEqual(try exact.load(canvasId: original.canvasId).lastSeq, 1)
        }
    }

    func testReopenRefusesUTF16DistinctCanvasIdentity() throws {
        try assertReopenRefusesDistinctIdentity(field: 0)
    }

    func testReopenRefusesUTF16DistinctDocumentIdentity() throws {
        try assertReopenRefusesDistinctIdentity(field: 1)
    }

    func testReopenRefusesUTF16DistinctSessionIdentity() throws {
        try assertReopenRefusesDistinctIdentity(field: 2)
    }

    func testReopenAcceptsExactPersistedUnicodeIdentity() throws {
        try withPopulatedUnicodeIdentity { url, original in
            let exact = try CanvasStorage(root: url, authority: original, canRead: { true }, canWrite: { true })
            let recovered = try exact.load(canvasId: original.canvasId)
            XCTAssertEqual(recovered.lastSeq, 1)
            XCTAssertEqual(recovered.events.count, 1)
            let body = try CanvasJSON.parse(XCTUnwrap(recovered.events.first).body)
            XCTAssertTrue(canvasExact(body["canvasId"]?.text, original.canvasId))
            XCTAssertTrue(canvasExact(body["documentId"]?.text, original.documentId))
            XCTAssertTrue(canvasExact(body["sessionId"]?.text, original.sessionId))
        }
    }
}
