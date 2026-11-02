import XCTest
@testable import FlightDeck
@MainActor
final class CanvasDeliveryCodexTests: XCTestCase {
    func testActualInboxInjectSuccessThenWakeFailureIsUncertainAndNeverBlindlyRetried() async throws { try await CanvasDeliveryCodexChecks.wakeFailure() }
    func testRevocationDuringReadinessPreventsInjection() async throws { try await CanvasDeliveryCodexChecks.revokeBeforeInjection() }
    func testRevocationAfterInjectionPreventsWakeAndRemainsUncertain() async throws { try await CanvasDeliveryCodexChecks.revokeAfterInjection() }
    func testDisabledFollowUpCannotPollWakeOrReinject() async throws { try await CanvasDeliveryCodexChecks.revokedFollowUp() }
    func testStatusReadFailureIsNotHandedOff() async throws { try await CanvasDeliveryCodexChecks.statusReadFailureIsNotHandedOff() }
    func testInjectFailureIsUncertain() async throws { try await CanvasDeliveryCodexChecks.injectFailureIsUncertain() }
}
