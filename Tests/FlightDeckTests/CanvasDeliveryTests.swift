import XCTest
@testable import FlightDeck
@MainActor
final class CanvasDeliveryTests: XCTestCase {
    func testAtomicCommitAndAttempt() async throws { try await CanvasDeliveryChecks.atomicCommitAndAttempt() }
    func testNativeAuthority() async throws { try await CanvasDeliveryChecks.nativeAuthority() }
    func testExpiredAndDuplicate() async throws { try await CanvasDeliveryChecks.expiredAndDuplicate() }
    func testExpiredUncommittedIntent() async throws { try await CanvasDeliveryChecks.expiredUncommittedIntent() }
    func testRepinnedDestination() async throws { try await CanvasDeliveryChecks.repinnedDestination() }
    func testUnavailableFallback() async throws { try await CanvasDeliveryChecks.unavailableFallback() }
    func testBusyOfflineResume() async throws { try await CanvasDeliveryChecks.busyOfflineResume() }
    func testLostAcknowledgment() async throws { try await CanvasDeliveryChecks.lostAcknowledgment() }
    func testRestartAfterAttempt() async throws { try await CanvasDeliveryChecks.restartAfterAttempt() }
    func testRestartBeforeAttempt() async throws { try await CanvasDeliveryChecks.restartBeforeAttempt() }
    func testDisablePolicy() async throws { try await CanvasDeliveryChecks.disablePolicy() }
    func testReceiptAfterLeaseLoss() async throws { try await CanvasDeliveryChecks.receiptAfterLeaseLoss() }
    func testBoundedContextAndWrongSession() async throws { try await CanvasDeliveryChecks.boundedContextAndWrongSession() }
    func testFrozenContextAndExport() async throws { try await CanvasDeliveryChecks.frozenContextAndExport() }
    func testReceiverIdNamespace() async throws { try CanvasDeliveryChecks.receiverIdNamespace() }
}
