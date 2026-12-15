import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The app really runs landings: the composition builds the service and the Integrator, the socket reaches
/// them, and the Integrator's tab is set up for its work.
@MainActor
final class LandingWiringTests: XCTestCase {
    private var rig: L3IntegrationRig!

    override func setUp() async throws { rig = try L3IntegrationRig.standard() }
    override func tearDown() async throws {
        await rig?.swarm.settle()
        rig = nil
    }

    func testTheCompositionBuildsTheLandings() throws {
        let landings = try XCTUnwrap(rig.store.flightControlGraph?.landings)
        XCTAssertTrue(rig.swarm.landings === landings.service)
        XCTAssertNotNil(rig.swarm.hasUnlandedWork)
        XCTAssertTrue(landings.service.helper === landings.integrator)
        XCTAssertNil(LiveLandings.route(rig.routing, project: rig.projectURL.path), "no rule names that kind, so Claude")
        let root = rig.store.resolvedSwarmsRoot.path
        landings.service.clockTick()
        for made in ["landings", "landing-tests"] { XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/" + made), made) }
    }

    func testTheIntegratorsTabReadsTheLogsAndUsesTheOneTaskStore() async throws {
        let project = rig.projectURL.path, folder = LaneNames.landing(checkout: project)
        for path in [folder, project + "/.beads"] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(atPath: project + ".fc") }
        FileManager.default.createFile(atPath: project + "/.beads/beads.db", contents: nil)
        let made = await rig.store.openIntegrator(project: project, .init(agent: .claude, overrides: LaunchOverrides(model: nil, knobs: [:]), readable: ["/logs"]),
                                                  folder: folder)
        let id = try XCTUnwrap(made), session = try XCTUnwrap(rig.store.session(for: id))
        XCTAssertEqual(session.title, "Integrator")
        XCTAssertFalse(session.swarmAgent)
        XCTAssertEqual(session.transcriptDirectory, folder)
        XCTAssertTrue(rig.store.isInLandingFolder(id))
        // Also when the tab starts again.
        guard case .claude(let flags) = rig.store.options(for: session, project: project) else { return XCTFail() }
        XCTAssertEqual(flags.values["--add-dir"], .list(["/logs"]))
        let environment = rig.store.launchEnvironment(for: session, adapter: rig.store.adapter(for: .claude, account: session.accountID), orphaned: false)
        XCTAssertEqual(environment["BEADS_DB"], project + "/.beads/beads.db")
        XCTAssertNil(environment["FLIGHT_DECK_SWARM"])
        let other = rig.store.newSession(in: rig.projectURL)
        XCTAssertFalse(rig.store.isInLandingFolder(other.id), "one that came back in the main checkout")
        guard case .claude(let plain) = rig.store.options(for: other, project: project) else { return XCTFail() }
        XCTAssertNil(plain.values["--add-dir"])
    }

    func testReadableFoldersAreAddedToTheUsersOwn() {
        var overrides = LaunchOverrides(model: nil, knobs: [:])
        XCTAssertTrue(overrides.isEmpty)
        overrides.readable = ["/logs", "/mine"]
        XCTAssertFalse(overrides.isEmpty)
        guard case .supported(.claude(let flags)) = ClaudeLaunchOverrides.apply(overrides, to: .claude(FlagSet(values: ["--add-dir": .list(["/mine"])]))) else { return XCTFail() }
        XCTAssertEqual(flags.values["--add-dir"], .list(["/mine", "/logs"]))
        let old = try? JSONDecoder().decode(LaunchOverrides.self, from: Data(#"{"knobs":{}}"#.utf8))
        XCTAssertEqual(old, LaunchOverrides(model: nil, knobs: [:]), "a tab saved before them")
    }

    func testTheSocketReachesTheLandingsAsTheRightCaller() async throws {
        let harness = FleetTestHarness(store: rig.store)
        harness.service.scopeLevel = { .full }
        let socket = "/tmp/fdlw-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: socket))
        defer { harness.service.stop() }
        func ask(_ op: String, as caller: String?) async -> String {
            let client = FleetClient(localCaller: caller)
            defer { client.disconnect() }
            let ready = expectation(description: "snapshot"), answered = expectation(description: "reply")
            var said = ""
            client.onFrame = { frame in
                switch frame {
                case .snapshot: ready.fulfill()
                case .landing(_, let reply): said = reply.text ?? reply.status; answered.fulfill()
                case .err(_, let code, _): said = code; answered.fulfill()
                default: break
                }
            }
            client.connect(toLocal: socket, lastSeq: 0)
            await fulfillment(of: [ready], timeout: 10)
            _ = client.send(FleetRequest.landing(WireLandingRequest(op: op)))
            await fulfillment(of: [answered], timeout: 10)
            return said
        }
        // codex runs its tabs' commands in one process, with no token when a person started it.
        let thread = "#codex-thread=" + UUID().uuidString.lowercased()
        let status = await ask("status", as: thread), person = await ask("resolved", as: nil), stranger = await ask("resolved", as: thread)
        XCTAssertEqual(status, LandingText.noBranches)
        XCTAssertNotEqual(person, "out_of_scope")
        XCTAssertEqual(stranger, "out_of_scope", "a thread of no tab is not a person")
        let tab = await ask("resolved", as: ControlEnvironment.token(for: UUID(), secret: harness.service.controlSecret))
        XCTAssertNotEqual(tab, "out_of_scope")
    }
}
