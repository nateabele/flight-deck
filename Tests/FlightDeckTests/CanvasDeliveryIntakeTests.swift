import XCTest
@testable import FlightDeck
@MainActor
final class CanvasDeliveryIntakeTests: XCTestCase {
    func testNoThreadInboxRefusesWithThreadsUnavailableAndNeverQueues() async throws { try await CanvasDeliveryIntakeChecks.threadsUnavailableNeverQueues() }
    func testTheAppNamesTheThreadAndThePageCannot() async throws { try await CanvasDeliveryIntakeChecks.grantNamesTheThreadAndPageCannot() }
    func testReceiptIsRecordedOnlyAfterDeliverSucceeds() async throws { try await CanvasDeliveryIntakeChecks.receiptOnlyAfterDeliverSucceeds() }
    func testAFailedHandoffLeavesNoReceiptAndRetriesTheSameMessage() async throws { try await CanvasDeliveryIntakeChecks.failureLeavesNoReceiptAndRetriesTheSameMessage() }
    func testALostAcknowledgmentRedeliversTheSameMessageID() async throws { try await CanvasDeliveryIntakeChecks.lostAcknowledgmentRedeliversTheSameMessageID() }
    func testARejectionIsFinalAndRepeatedFailuresBecomeUncertain() async throws { try await CanvasDeliveryIntakeChecks.aRejectionIsFinalAndRepeatedFailuresBecomeUncertain() }
    func testARowStaysQueuedWhileNoInboxIsInstalled() async throws { try await CanvasDeliveryIntakeChecks.rowStaysQueuedWhileNoInboxIsInstalled() }
    func testTabDescriptorsHashAsBefore() throws { try CanvasDeliveryIntakeChecks.tabDescriptorsHashAsBefore() }
}
