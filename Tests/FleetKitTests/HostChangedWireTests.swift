import XCTest
import FleetKit

/// `host.changed` (`flightdeck tail`'s host event) and the interruption fields on `WireHost` and
/// `WireHostInfo`: the shapes Quarry' scripts read, and the older-peer rules.
final class HostChangedWireTests: XCTestCase {
    let notice = WireHostInterruption(action: "terminate", time: "2026-11-09T08:22:00Z", source: "aws")

    private func json(_ value: some Encodable) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try e.encode(value), as: UTF8.self)
    }

    func testHostChangedShapeIsPinned() throws {
        let event = FleetEvent.hostChanged(WireHost(name: "cloudq2", platform: "Linux", status: "reclaiming",
                                                    detail: "aws spot interruption: terminate at 2026-11-09T08:22:00Z",
                                                    lastSeenAt: nil, interruption: notice))
        XCTAssertEqual(try json(event),
            #"{"host":{"detail":"aws spot interruption: terminate at 2026-11-09T08:22:00Z","interruption":{"action":"terminate","source":"aws","time":"2026-11-09T08:22:00Z"},"name":"cloudq2","platform":"Linux","status":"reclaiming"},"t":"host.changed"}"#)
        XCTAssertEqual(try JSONDecoder().decode(FleetEvent.self, from: JSONEncoder().encode(event)), event)
    }

    /// A row from a Mac before the field decodes with none; a row with none writes no key.
    func testInterruptionIsOptionalBothWays() throws {
        let old = #"{"name":"m3","platform":"macOS","status":"online"}"#
        XCTAssertNil(try JSONDecoder().decode(WireHost.self, from: Data(old.utf8)).interruption)
        XCTAssertFalse(try json(WireHost(name: "m3", platform: nil, status: "online", detail: nil, lastSeenAt: nil)).contains("interruption"))
        let oldInfo = #"{"arch":"x","diskFreeBytes":1,"hostName":"h","hostdVersion":"0.1.0","name":"h","osVersion":"x","platform":"Linux","xcode":[]}"#
        XCTAssertNil(try JSONDecoder().decode(WireHostInfo.self, from: Data(oldInfo.utf8)).interruption)
    }

    /// Hosts are not fleet state: the event changes no snapshot, and a gap keeps a host's last row.
    func testHostChangedFoldsToNothingAndKeepsTheLastRowPerHost() {
        let snapshot = FleetSnapshot(projects: [])
        let a1 = FleetEvent.hostChanged(WireHost(name: "a", platform: nil, status: "online", detail: nil, lastSeenAt: nil))
        let a2 = FleetEvent.hostChanged(WireHost(name: "a", platform: nil, status: "reclaiming", detail: nil, lastSeenAt: nil, interruption: notice))
        let b = FleetEvent.hostChanged(WireHost(name: "b", platform: nil, status: "offline", detail: nil, lastSeenAt: nil))
        XCTAssertEqual(snapshot.applying([a1, a2, b]), snapshot)
        XCTAssertEqual(FleetReplay.fold([a1, b, a2]), [b, a2])
    }

    func testPeersClaimTheHostsCapability() {
        XCTAssertTrue(FleetCapability.supported.contains(FleetCapability.hosts))
    }
}
