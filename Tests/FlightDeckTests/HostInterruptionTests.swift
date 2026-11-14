import Combine
import FleetKit
import HostKit
import XCTest
@testable import FlightDeck

/// The controller half of the cloud interruption notice: a hostd's `hostEvent` push becomes a
/// "reclaiming" `host ls` row, a `host.changed` event for `flightdeck tail`, an `interruption`
/// in `host info`, and a mark on the infra machine.
@MainActor
final class HostInterruptionTests: XCTestCase {
    let clock = ManualHostLinkClock()
    let dialer = FakeHostDialer()
    let notice = HostInterruption(action: "terminate", time: "2026-11-09T08:22:00Z", source: "aws")
    var url: URL!

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("hosts-\(UUID()).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    /// A started service with one host, and that host's first connection, acked.
    private func onlineHost() async throws -> (HostService, HostRecord, FakeHostConnection) {
        let registry = HostRegistry(fileURL: url, secrets: InMemoryHostSecretStore())
        let record = try registry.add(key: .mint(), name: "cloudq2", serviceName: "fd-cloudq2", endpoints: ["10.0.0.5:47410"])
        let service = HostService(registry: registry, controllerName: "c", dial: dialer, clock: clock)
        service.start()
        try await waitUntil { self.dialer.connections.count == 1 }
        let c = dialer.connections[0]
        c.onReady?()
        c.say(.helloAck(protocolVersion: .current, capabilities: [.hostInfo], hostName: "cloudq2"))
        XCTAssertEqual(service.statuses[record.slot], .online(hostName: "cloudq2"))
        return (service, record, c)
    }

    private func row(_ service: HostService) -> WireHost { HostProjection.rows(service)[0] }

    /// Pushed notice → reclaiming; the drop that follows → offline with the notice as the
    /// reason; the next hello's "no notice" → online again.
    func testPushedNoticeDrivesTheHostRow() async throws {
        let (service, record, c) = try await onlineHost()
        XCTAssertEqual(row(service).status, "online")

        c.say(.hostEvent(.interruption(notice)))
        XCTAssertEqual(service.interruptions[record.slot], notice)
        XCTAssertEqual(row(service).status, "reclaiming")
        XCTAssertEqual(row(service).detail, "aws spot interruption: terminate at 2026-11-09T08:22:00Z")
        XCTAssertEqual(row(service).interruption,
                       WireHostInterruption(action: "terminate", time: "2026-11-09T08:22:00Z", source: "aws"))

        c.hostClosed()
        XCTAssertEqual(row(service).status, "offline")
        XCTAssertEqual(row(service).detail, "reclaimed (aws spot interruption: terminate at 2026-11-09T08:22:00Z)")

        // A host that comes back (the notice was withdrawn) says so on its hello.
        clock.advance(by: 1) // the first backoff step; a longer jump would also time the redial out
        try await waitUntil { self.dialer.connections.count == 2 }
        let again = dialer.connections[1]
        again.onReady?()
        again.say(.helloAck(protocolVersion: .current, capabilities: [.hostInfo], hostName: "cloudq2"))
        again.say(.hostEvent(.interruption(nil)))
        XCTAssertNil(service.interruptions[record.slot])
        XCTAssertEqual(row(service).status, "online")
        XCTAssertNil(row(service).detail)
    }

    /// `host.info` is as current as a push, both ways, and its notice reaches `host info`.
    func testHostInfoReplyCarriesAndUpdatesTheNotice() async throws {
        let (service, record, c) = try await onlineHost()
        // The first online asks host.info for the platform; answer it with a notice.
        try await waitUntil { c.requestIDs.count == 1 }
        var info = HostInfo(hostName: "cloudq2", platform: "Linux", osVersion: "x", arch: "x86_64",
                            hostdVersion: "0.2.0", xcode: [], docker: nil, diskFreeBytes: 1)
        info.interruption = notice
        c.say(.reply(id: c.requestIDs[0], .hostInfo(info)))
        try await waitUntil { service.interruptions[record.slot] != nil }
        XCTAssertEqual(HostProjection.info(record, info).interruption?.action, "terminate")
        XCTAssertEqual(HostProjection.info(record, info).interruption?.time, "2026-11-09T08:22:00Z")
    }

    func testForgettingAHostDropsItsNotice() async throws {
        let (service, record, c) = try await onlineHost()
        c.say(.hostEvent(.interruption(notice)))
        service.forget(slot: record.slot)
        XCTAssertNil(service.interruptions[record.slot])
    }

    /// The relay turns each changed row into one `host.changed`, and an unchanged one into none.
    func testRelayRecordsOneEventPerChangedRow() async throws {
        let (service, _, c) = try await onlineHost()
        var recorded: [FleetEvent] = []
        let relay = HostEventRelay(hosts: service) { recorded += $0 }
        c.say(.hostEvent(.interruption(notice)))
        c.say(.hostEvent(.interruption(notice)))
        XCTAssertEqual(recorded.count, 1)
        guard case .hostChanged(let host)? = recorded.first else { return XCTFail("\(recorded)") }
        XCTAssertEqual(host.name, "cloudq2")
        XCTAssertEqual(host.status, "reclaiming")
        XCTAssertEqual(host.interruption?.source, "aws")
        c.hostClosed()
        guard case .hostChanged(let dropped)? = recorded.last else { return XCTFail("\(recorded)") }
        XCTAssertEqual(dropped.status, "offline")
        withExtendedLifetime(relay) {}
    }

    /// Only a peer that claimed `hosts` is sent the event; an older phone's decoder would throw.
    func testHostChangedIsWithheldFromPeersWithoutTheCapability() {
        let event = FleetEvent.hostChanged(WireHost(name: "h", platform: nil, status: "reclaiming", detail: nil, lastSeenAt: nil))
        XCTAssertEqual(FleetService.requiredCapability(for: event), FleetCapability.hosts)
        let frames = [ServerFrame.event(seq: 1, event)]
        XCTAssertEqual(FleetService.deliverable(frames, caps: []).count, 0)
        XCTAssertEqual(FleetService.deliverable(frames, caps: [FleetCapability.hosts]).count, 1)
    }

    // MARK: CLI output

    func testHostTableShowsReclaimingAsLiveWithItsReason() {
        let now = Date()
        let text = CLIOutput.table([
            WireHost(name: "cloudq2", platform: "Linux", status: "reclaiming",
                     detail: "aws spot interruption: terminate at 2026-11-09T08:22:00Z",
                     lastSeenAt: now.addingTimeInterval(-7200)),
        ], now: now)
        XCTAssertEqual(text.components(separatedBy: "\n").last,
                       "cloudq2  Linux     reclaiming: aws spot interruption: terminate at 2026-11-09T08:22:00Z  now")
    }

    func testHostInfoShowsTheNotice() {
        let text = CLIOutput.hostInfo(WireHostInfo(
            name: "cloudq2", hostName: "ip-1", platform: "Linux", osVersion: "Ubuntu", arch: "x86_64",
            hostdVersion: "0.2.0", xcode: [], docker: nil, diskFreeBytes: 1,
            interruption: WireHostInterruption(action: "terminate", time: "2026-11-09T08:22:00Z", source: "aws")))
        XCTAssertEqual(text.components(separatedBy: "\n").last, "reclaim:   terminate at 2026-11-09T08:22:00Z (aws)")
    }

    // MARK: Infra

    /// The machine record follows its host's notice, so `infra ls` and `infra.json` mark it.
    func testInfraMachineIsMarkedWhileItsHostIsBeingReclaimed() throws {
        let h = try InfraHarness()
        let slot = UUID()
        try h.registry.upsert(.fixture(name: "cloudq2", slot: slot))
        try h.registry.upsert(.fixture(name: "other", slot: UUID()))
        let service = h.service
        h.hosts.interrupted(slot, notice) // not paired in the host registry, so ignored…
        XCTAssertNil(h.registry.machines.first { $0.name == "cloudq2" }?.interruption)

        let record = try h.hosts.registry.add(key: .mint(), name: "cloudq2", serviceName: "fd-cloudq2", endpoints: [])
        var machine = h.registry.machines.first { $0.name == "cloudq2" }!
        machine.slot = record.slot
        try h.registry.upsert(machine)
        h.hosts.interrupted(record.slot, notice)
        let marked = try XCTUnwrap(h.registry.machines.first { $0.name == "cloudq2" })
        XCTAssertEqual(marked.interruption, notice)
        XCTAssertNil(h.registry.machines.first { $0.name == "other" }?.interruption)
        XCTAssertEqual(service.wire(marked, now: InfraMachine.fixtureNow).interruption?.action, "terminate")
        XCTAssertTrue(service.costLine(for: marked, now: InfraMachine.fixtureNow).hasSuffix("reclaiming: terminate at 2026-11-09T08:22:00Z"))
        // Persisted: a relaunch reads the mark back.
        XCTAssertEqual(InfraRegistry(fileURL: h.root.appendingPathComponent("infra.json"),
                                     workRoot: h.root.appendingPathComponent("infra")).machines.first { $0.name == "cloudq2" }?.interruption,
                       notice)

        h.hosts.interrupted(record.slot, nil)
        XCTAssertNil(h.registry.machines.first { $0.name == "cloudq2" }?.interruption)
    }

    func testInfraTableSaysReclaiming() {
        let m = WireInfraMachine(name: "cloudq2", cloud: "aws", instanceType: "m6i.4xlarge", region: "us-east-1",
                                 state: "ready", network: "tailnet", hourlyUsd: 0.7, spentUsd: 0.2, ttlRemaining: 600,
                                 monthUsd: 1, monthCapUsd: nil, failure: nil, costLine: "x",
                                 interruption: WireHostInterruption(action: "terminate", time: "t", source: "aws"))
        XCTAssertTrue(InfraOutput.table([m]).components(separatedBy: "\n")[1].contains("reclaiming"))
    }
}
