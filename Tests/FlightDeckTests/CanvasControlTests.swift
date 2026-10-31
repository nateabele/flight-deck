import XCTest
import FleetKit
@testable import FlightDeck

@MainActor
final class CanvasControlTests: XCTestCase {
    final class Runtime: CanvasEngineRuntime {
        let replay: () throws -> Void
        init(_ replay: @escaping () throws -> Void) { self.replay = replay }
        func boot() async throws { try replay() }
        func submit(_ command: String) async throws -> String { "{}" }
        func show() {}; func closeView() {}; func stop() {}
    }
    func testDefaultOffSeamDoesNotInventOptIn() {
        let name = "CanvasPreferencesTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        XCTAssertFalse(CanvasPreferences.isEnabled(defaults))
        defaults.set(true,forKey:CanvasPreferences.enabledKey); XCTAssertTrue(CanvasPreferences.isEnabled(defaults))
    }
    func testScopeOwnershipSpoofingAndDisabledReadExportWithoutEngine() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let me=UUID(), other=UUID(), project=UUID(); var enabled=true, boots=0
        let service=CanvasControl(root:root,resources:root,enabled:{enabled},ownerProject:{$0 == me || $0 == other ? project : nil})
        service.runtimeFactory={ _,_,_,replay,_ in boots += 1; return Runtime(replay) }
        let create=WireCanvasRequest(operation:"create")
        for (caller,scope) in [(ControlCaller.invalid,ControlScopeLevel.full),(.session(me),.readOnly)] {
            do { _=try await service.request(create,caller:caller,scope:scope); XCTFail("unauthorized create") } catch {}
        }
        do { _=try await service.request(.init(operation:"create",session:other),caller:.session(me),scope:.full); XCTFail("spoofed owner") } catch {}
        let created=try CanvasJSON.parse(Data(try await service.request(create,caller:.session(me),scope:.ownSession).utf8))
        let id=created["canvasId"]!.text!
        XCTAssertEqual(boots,1)
        for op in ["read","export","open","apply"] {
            do { _=try await service.request(.init(operation:op,canvasId:id,json:op == "apply" ? "{}" : nil),caller:.session(other),scope:.ownSession); XCTFail("foreign \(op)") }
            catch let e as CanvasControlError { XCTAssertEqual(e.code,"out_of_scope") }
        }
        enabled=false; service.refreshEnablement()
        let reopened=CanvasControl(root:root,resources:root,enabled:{false},ownerProject:{_ in nil})
        reopened.runtimeFactory={ _,_,_,_,_ in XCTFail("read booted WebKit"); throw CanvasStorageError.authority }
        for op in ["read","export","status"] {
            let json=try await reopened.request(.init(operation:op,canvasId:id),caller:.session(me),scope:.readOnly)
            XCTAssertFalse(json.isEmpty)
        }
        do { _=try await reopened.request(.init(operation:"apply",canvasId:id,json:"{}"),caller:.session(me),scope:.full); XCTFail("cached skill wrote disabled") }
        catch let e as CanvasControlError { XCTAssertEqual(e.code,"canvas_disabled") }
        XCTAssertEqual(boots,1)
    }
    final class OfflineChannel: CanvasDeliveryChannel {
        func destination(sessionId: String) async -> CanvasDeliveryDestination { .init(generation: "g", availability: .offline) }
        func deliver(_ descriptor: CanvasDeliveryDescriptor, receiverId: String, context: Data) async throws -> CanvasDeliveryOutcome { .unavailable }
    }
    private func waitUntil(_ condition: @escaping () -> Bool, _ message: String) async throws {
        for _ in 0..<500 { if condition() { return }; try await Task.sleep(nanoseconds: 2_000_000) }
        XCTFail(message)
    }
    /// A read/export opens storage with no lease; its timer stops. Opening the cached canvas
    /// later must rearm polling, or queued rows of an offline receiver are stranded.
    func testOpeningCachedCanvasAfterLeaselessReadRearmsDeliveryPolling() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let me=UUID(), project=UUID(), channel=OfflineChannel()
        let creator=CanvasControl(root:root,resources:root,enabled:{true},ownerProject:{$0 == me ? project : nil})
        creator.runtimeFactory={ _,_,_,replay,_ in Runtime(replay) }
        let id=try CanvasJSON.parse(Data(try await creator.request(.init(operation:"create"),caller:.session(me),scope:.ownSession).utf8))["canvasId"]!.text!
        let control=CanvasControl(root:root,resources:root,enabled:{true},ownerProject:{$0 == me ? project : nil})
        control.deliveryChannel=channel; control.deliveryBaseDelay=0.01
        control.runtimeFactory={ _,_,_,replay,_ in Runtime(replay) }
        _=try await control.request(.init(operation:"read",canvasId:id),caller:.session(me),scope:.readOnly)
        XCTAssertTrue(control.isDeliveryPollingArmed, "opening storage arms polling")
        try await waitUntil({ !control.isDeliveryPollingArmed }, "lease-less timer did not stop")
        let stoppedStarts=control.deliveryPollingStarts
        _=try await control.request(.init(operation:"open",canvasId:id),caller:.session(me),scope:.ownSession)
        try await waitUntil({ control.deliveryPollingStarts > stoppedStarts }, "acquiring a lease on the cached canvas did not rearm polling")
    }
    func testWirePreservesOpaqueJSONStringAndCorrelation() throws {
        let json=#"{"é":1,"e\u0301":2,"text":"$&"}"#
        let request=FleetRequest.canvas(.init(operation:"apply",canvasId:"canvas",json:json))
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self,from:JSONEncoder().encode(request)),request)
        let frame=ServerFrame.canvas(cid:9,json:json)
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self,from:JSONEncoder().encode(frame)),frame)
        XCTAssertEqual(frame.correlationID,9); XCTAssertFalse(frame.continuesStream)
        XCTAssertFalse(ControlScope.permits(request,level:.full,caller:.invalid))
    }
    func testCanvasRoutesThroughAuthenticatedExistingLocalControlSocket() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let store=SessionStore(provider:StubProvider(),persistence:nil)
        let harness=FleetTestHarness(store:store)
        defer { harness.service.stop() }
        let me=UUID(), project=UUID();var enabled=true
        let canvas=CanvasControl(root:root.appendingPathComponent("Canvas"),resources:root,enabled:{enabled},ownerProject:{$0 == me ? project : nil})
        canvas.runtimeFactory={_,_,_,replay,_ in Runtime(replay)}
        harness.service.canvas=canvas;harness.service.scopeLevel={.ownSession}
        let path=root.appendingPathComponent("control.sock")
        try await harness.service.startLocal(at:path)
        let token=ControlEnvironment.token(for:me,secret:harness.service.controlSecret)
        let client=FleetClient(localCaller:token)
        defer {client.disconnect()}
        let created=expectation(description:"authenticated canvas create")
        var id:String?
        client.onReady={_=client.send(.canvas(.init(operation:"create")))}
        client.onFrame={frame in if case .canvas(_,let json)=frame {
            let value=try? CanvasJSON.parse(Data(json.utf8));id=value?["canvasId"]?.text
            XCTAssertEqual(value?["sessionId"]?.text,me.uuidString);created.fulfill()
        }}
        client.connect(toLocal:path.path,lastSeq:0)
        await fulfillment(of:[created],timeout:5)
        let canvasID=try XCTUnwrap(id)
        enabled=false;canvas.refreshEnablement()
        let read=expectation(description:"disabled native read")
        client.onFrame={frame in if case .canvas(_,let json)=frame {XCTAssertTrue(json.contains("recovery"));read.fulfill()}}
        _=client.send(.canvas(.init(operation:"read",canvasId:canvasID)))
        await fulfillment(of:[read],timeout:5)
        let invalid=FleetClient(localCaller:"forged")
        defer {invalid.disconnect()}
        let refused=expectation(description:"invalid token refused")
        invalid.onReady={_=invalid.send(.canvas(.init(operation:"read",canvasId:canvasID)))}
        invalid.onFrame={frame in if case .err(_,let code,_)=frame {XCTAssertEqual(code,"out_of_scope");refused.fulfill()}}
        invalid.connect(toLocal:path.path,lastSeq:0)
        await fulfillment(of:[refused],timeout:5)
    }

}
