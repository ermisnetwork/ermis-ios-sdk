import XCTest
import CryptoKit
import open_mls_ios
@testable import ErmisChat

final class MlsContinuousRejoinRaceTests: XCTestCase {
    func testCannotDecryptOwnMessageRecoversFromCiphertextBoundCache() {
        let ciphertext = Data("own-mls-ciphertext-cycle-26".utf8)
        let hash = Data(SHA256.hash(data: ciphertext))
        let wrongHash = Data(SHA256.hash(data: Data("different-ciphertext".utf8)))

        XCTAssertTrue(
            E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                error: MlsError.CannotDecryptOwnMessage(message: "own_echo"),
                cachedCiphertextHash: hash,
                ciphertext: ciphertext
            )
        )
        XCTAssertFalse(
            E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                error: MlsError.CannotDecryptOwnMessage(message: "own_echo"),
                cachedCiphertextHash: wrongHash,
                ciphertext: ciphertext
            )
        )
        XCTAssertFalse(
            E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
                error: MlsError.CannotDecryptOwnMessage(message: "own_echo"),
                cachedCiphertextHash: nil,
                ciphertext: ciphertext
            )
        )
    }

    func testDelayedHttpSelfLeaveCannotDeleteNewerRejoinedGroup() {
        let leftRequestedAt = Date(timeIntervalSince1970: 1_000.0)
        let newerJoinAt = Date(timeIntervalSince1970: 1_000.4)
        let olderJoinAt = Date(timeIntervalSince1970: 999.0)

        // Newer Welcome join supersedes delayed HTTP self-leave callback.
        XCTAssertTrue(
            E2eRepository.shouldSkipSelfLeaveDelete(
                joinedAt: newerJoinAt,
                memberCreatedAt: olderJoinAt,
                isJoinedOrPending: false,
                removedAt: leftRequestedAt
            )
        )
        // Newer pending/active re-invite supersedes delayed HTTP self-leave callback.
        XCTAssertTrue(
            E2eRepository.shouldSkipSelfLeaveDelete(
                joinedAt: olderJoinAt,
                memberCreatedAt: newerJoinAt,
                isJoinedOrPending: true,
                removedAt: leftRequestedAt
            )
        )
        // Normal leave with no newer join/re-invite proceeds with deletion.
        XCTAssertFalse(
            E2eRepository.shouldSkipSelfLeaveDelete(
                joinedAt: olderJoinAt,
                memberCreatedAt: olderJoinAt,
                isJoinedOrPending: false,
                removedAt: leftRequestedAt
            )
        )
    }

    func testGapGateObserveKnownSeqBridgesSystemNoticesAndOwnSendsAcrossRepeatedCycles() {
        var escalations: [(String, String, String)] = []
        let gate = E2eeRealtimeGapGate<String>(
            reorderHoldInterval: 60,
            scheduleTimeout: { _, _ in {} },
            onGapEscalated: { scope, route, reason in
                escalations.append((scope, route, reason))
            }
        )
        let cid = "team:rejoin-loop"

        // Simulate 20 rapid leave/rejoin cycles with interleaved encrypted messages,
        // system join/leave notices, and own sends arriving while earlier decrypts are in flight.
        for cycle in 0..<20 {
            let base = UInt64(cycle * 10 + 1)
            XCTAssertEqual(gate.evaluateIncoming(routeCid: cid, scopeCid: cid, seq: base, item: "m\(base)"), .processNow)
            gate.recordContiguousSeq(routeCid: cid, scopeCid: cid, seq: base)

            // m(base+1) is still decrypting; system notice at base+2 and encrypted m(base+3) arrive early!
            XCTAssertTrue(gate.observeKnownSeq(routeCid: cid, scopeCid: cid, seq: base + 2).isEmpty)
            XCTAssertEqual(
                gate.evaluateIncoming(routeCid: cid, scopeCid: cid, seq: base + 3, item: "m\(base + 3)"),
                .holdReorder
            )

            // Once m(base+1) finishes decrypting, gate steps over known system seq base+2
            // and immediately drains m(base+3) with ZERO gap escalations.
            let drained = gate.recordContiguousSeq(routeCid: cid, scopeCid: cid, seq: base + 1)
            XCTAssertEqual(drained, ["m\(base + 3)"])
            XCTAssertEqual(gate.lastContiguousSeq(for: cid), base + 2)
            XCTAssertEqual(
                gate.evaluateIncoming(routeCid: cid, scopeCid: cid, seq: base + 3, item: "m\(base + 3)"),
                .processNow
            )
            gate.recordContiguousSeq(routeCid: cid, scopeCid: cid, seq: base + 3)

            // Leave clears scope completely before next cycle.
            gate.clearScope(cid)
            XCTAssertNil(gate.lastContiguousSeq(for: cid))
            XCTAssertFalse(gate.isScopeGapLocked(cid))
        }
        XCTAssertTrue(escalations.isEmpty)
    }

    func testEncryptedMessageStateStoreClearScopeIsolatesTargetChannel() {
        let store = EncryptedMessageStateStore()
        let keyA = EncryptedMessageStateStore.Key(cid: "team:a", id: "m1", ciphertext: Data([1, 2, 3]))
        let keyB = EncryptedMessageStateStore.Key(cid: "team:b", id: "m2", ciphertext: Data([4, 5, 6]))

        store.set(.unavailable, for: keyA)
        store.set(.failed, for: keyB)
        XCTAssertEqual(store.state(for: keyA), .unavailable)
        XCTAssertEqual(store.state(for: keyB), .failed)

        store.clearScope("team:a")
        XCTAssertEqual(store.state(for: keyA), .encrypted)
        XCTAssertEqual(store.state(for: keyB), .failed)
    }
}
