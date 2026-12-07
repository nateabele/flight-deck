import XCTest
@testable import FlightDeck

@MainActor
final class SessionEnvironmentFlywheelTests: XCTestCase {
    private func makeStore() -> PreferencesStore {
        PreferencesStore(persistence: nil)
    }

    func testOnlyAgentNameIsSet() {
        let identity = FlywheelIdentity(agentName: "BlueFalcon", project: "/tmp/p")
        XCTAssertEqual(identity.environment, ["AGENT_NAME": "BlueFalcon"])
        let env = makeStore().sessionEnvironment(for: nil, flywheel: identity, inherited: [:])
        XCTAssertEqual(env["AGENT_NAME"], "BlueFalcon")
        XCTAssertEqual(env.keys.filter { $0.hasPrefix("AGENT_MAIL") }, [])
    }

    func testNoIdentityLeavesEnvUnchanged() {
        let store = makeStore()
        let base = store.sessionEnvironment(for: nil)
        let same = store.sessionEnvironment(for: nil, flywheel: nil)
        XCTAssertEqual(base, same)
        XCTAssertNil(same["AGENT_NAME"])
    }
}
