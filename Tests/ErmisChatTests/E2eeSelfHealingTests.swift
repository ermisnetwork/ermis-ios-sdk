import XCTest
import open_mls_ios
@testable import ErmisChat

final class E2eeSelfHealingTests: XCTestCase {
    private struct SyntheticMlsError: Error, CustomStringConvertible {
        let description: String
    }

    func testTerminalApplicationDecryptErrorQuarantinesIrreversiblePastKeyAndConsumedFailures() {
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.MessageAlreadyConsumed(message: "consumed")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "TooDistantInThePast")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "NoPastEpochData")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "EpochTooOld")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "The message is from an epoch too far in the past.")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "Generation is too old to be processed.")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "CannotDecryptOwnMessage")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "Cannot decrypt own messages.")))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "The requested secret was deleted to preserve forward secrecy.")))

        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.InvalidMessage(message: "Invalid message"), localEpoch: 9, incomingEpoch: 7))
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.InvalidMessage(message: "Invalid message"), localEpoch: 9, incomingEpoch: 9))
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.InvalidMessage(message: "Invalid message"), localEpoch: 9, incomingEpoch: 10))
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.EpochConflict(message: "wrong epoch")))
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.GroupNotFound(message: "missing")))
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(SyntheticMlsError(description: "TooDistantInTheFuture")))
    }

    func testAutoHealPolicyEnforcesBoundedBackoffEscalationAndExcludesManualIntervention() {
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.needsRetry))
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.infrastructureRetryable))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.manualInterventionRequired))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.clientUpgradeRequired))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.ready))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.recovered))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(nil))

        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 0), 3)
        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 1), 10)
        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 2), 30)
        XCTAssertNil(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 3))

        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateAutoHeal(attemptNumber: 1))
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldEscalateAutoHeal(attemptNumber: 2))
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldEscalateAutoHeal(attemptNumber: 3))
    }

    func testManualRetryEscalationPolicyRespectsManualInterventionAndUpgradeGates() {
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.needsRetry))
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.infrastructureRetryable))
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.failed))
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.waitingForRepair))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.needsRetry, manualInterventionRequired: true))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.manualInterventionRequired))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.clientUpgradeRequired))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.ready))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.recovered))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.historyIncomplete))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.syncing))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(nil))
    }
}
