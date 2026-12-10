import CryptoKit
import Foundation
import open_mls_ios
import XCTest
@testable import ErmisChat

/// Layer 5 Chaos CI (iOS): 5-Layer Defense Against `InvalidMessage` / `TooDistantInThePast`.
///
/// Covers:
/// - Layer 3: Real OpenMLS UniFFI `out_of_order_tolerance = 128`, `max_past_epochs = 16`, and
///   structured `MlsError` cases (`TooDistantInThePast`, `TooDistantInTheFuture`, `WrongEpoch`,
///   `NoPastEpochData`, `CannotDecryptOwnMessage`, `AeadDecryptionError`) + `E2eeSelfHealingPolicy`
///   and `MlsIncomingTrace.errorClass`.
/// - Layer 5 Chaos 1: 100-message Out-of-Order WS Storm (skips > 15 and > 50+) -> `E2eeRealtimeGapGate`
///   + sequential `scope_sync` recovers 100/100 with 0 `TooDistantInThePast`.
/// - Layer 5 Chaos 2: (a) 50ms micro-reorder swap (gap <= 5) -> 0 HTTP `/sync`, `microReorderHits == 1`;
///   (b) dropped 25 WS msgs + #50 arrives -> blocks ratchet, escalates to `scope_sync`, recovers 1..50
///   in exact order; (c) 250ms reorder timeout -> escalates to `scope_sync`.
/// - Layer 5 Chaos 3: Crash/SIGKILL between decrypt & DB persist (including epoch-boundary
///   `E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext` for exact SHA-256 hash) +
///   same-epoch `TooDistantInThePast` LKG backup rollback & sequential replay (0 lost msgs) while
///   strictly honoring `outboundFence` (0% AEAD nonce reuse).
final class Def5AntiTooDistantChaosTests: XCTestCase {

    private final class VirtualTimerScheduler {
        final class Entry {
            let fireAt: TimeInterval
            var cancelled = false
            let block: () -> Void
            init(fireAt: TimeInterval, block: @escaping () -> Void) {
                self.fireAt = fireAt
                self.block = block
            }
        }

        var now: TimeInterval = 0
        private var entries: [Entry] = []

        func schedule(_ delay: TimeInterval, _ block: @escaping () -> Void) -> () -> Void {
            let entry = Entry(fireAt: now + delay, block: block)
            entries.append(entry)
            return { entry.cancelled = true }
        }

        func advance(by seconds: TimeInterval) {
            now += seconds
            while true {
                let candidates = entries.enumerated().filter { !$0.element.cancelled && $0.element.fireAt <= now }
                guard let next = candidates.min(by: { $0.element.fireAt < $1.element.fireAt }) else { break }
                entries.remove(at: next.offset)
                next.element.block()
            }
        }
    }

    private final class StrictRatchetModel {
        let tolerance: Int
        private(set) var maxProcessedGen: Int = 0
        private(set) var decryptedInOrder: [Int] = []
        private(set) var tooDistantErrors: Int = 0

        init(tolerance: Int = 128) {
            self.tolerance = tolerance
        }

        func process(_ gen: Int) -> Bool {
            if maxProcessedGen - gen > tolerance {
                tooDistantErrors += 1
                return false
            }
            if gen > maxProcessedGen {
                maxProcessedGen = gen
            }
            if !decryptedInOrder.contains(gen) {
                decryptedInOrder.append(gen)
            }
            return true
        }

        func snapshot() -> Data {
            Data("\(maxProcessedGen)".utf8)
        }

        func restoreSnapshot(_ data: Data) -> Bool {
            guard let text = String(data: data, encoding: .utf8), let val = Int(text) else { return false }
            maxProcessedGen = val
            return true
        }
    }

    func testDef5Layer3RealOpenMlsTolerance128PastEpochs16AndStructuredErrors() throws {
        let aliceProvider = Provider()
        let bobProvider = Provider()
        let alice = try Identity(provider: aliceProvider, userId: "alice-ios-def5")
        let bob = try Identity(provider: bobProvider, userId: "bob-ios-def5")

        let aliceGroup = try Group.createWithCid(provider: aliceProvider, founder: alice, cid: "team:ios-def5")
        let addBob = try aliceGroup.addMembers(
            provider: aliceProvider,
            sender: alice,
            newMembers: [try bob.keyPackage(provider: bobProvider)]
        )
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: try XCTUnwrap(addBob.welcome),
            ratchetTree: try RatchetTree.fromBytes(data: try aliceGroup.exportRatchetTree().toBytes())
        )

        // 1. Out-of-order tolerance = 128: distance 120 succeeds, distance 138 throws MlsError.TooDistantInThePast.
        var cts: [Data] = []
        cts.reserveCapacity(140)
        for i in 0..<140 {
            cts.append(try aliceGroup.createMessage(provider: aliceProvider, sender: alice, plaintext: Data("m-\(i)".utf8)))
        }
        let pt120 = try bobGroup.processMessage(provider: bobProvider, msg: cts[120])
        XCTAssertEqual(String(data: try XCTUnwrap(pt120.content), encoding: .utf8), "m-120")
        let pt0 = try bobGroup.processMessage(provider: bobProvider, msg: cts[0])
        XCTAssertEqual(String(data: try XCTUnwrap(pt0.content), encoding: .utf8), "m-0")
        let pt139 = try bobGroup.processMessage(provider: bobProvider, msg: cts[139])
        XCTAssertEqual(String(data: try XCTUnwrap(pt139.content), encoding: .utf8), "m-139")

        do {
            _ = try bobGroup.processMessage(provider: bobProvider, msg: cts[1])
            XCTFail("Expected MlsError.TooDistantInThePast")
        } catch let err as MlsError {
            guard case .TooDistantInThePast = err else {
                return XCTFail("Expected TooDistantInThePast, got \(err)")
            }
            XCTAssertEqual(MlsIncomingTrace.errorClass(err), "too_distant_in_the_past")
            XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(err))
        }

        // 2. Own message -> MlsError.CannotDecryptOwnMessage.
        do {
            _ = try aliceGroup.processMessage(provider: aliceProvider, msg: cts[139])
            XCTFail("Expected MlsError.CannotDecryptOwnMessage")
        } catch let err as MlsError {
            guard case .CannotDecryptOwnMessage = err else {
                return XCTFail("Expected CannotDecryptOwnMessage, got \(err)")
            }
            XCTAssertEqual(MlsIncomingTrace.errorClass(err), "cannot_decrypt_own_message")
            XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(err))
        }

        // 3. Past epochs = 16: 12 past epochs succeeds, 17 past epochs throws MlsError.NoPastEpochData.
        let oldCtA = try aliceGroup.createMessage(provider: aliceProvider, sender: alice, plaintext: Data("old-a".utf8))
        let oldCtB = try aliceGroup.createMessage(provider: aliceProvider, sender: alice, plaintext: Data("old-b".utf8))
        for _ in 0..<12 {
            let upd = try aliceGroup.selfUpdate(provider: aliceProvider, sender: alice)
            try aliceGroup.mergePendingCommit(provider: aliceProvider)
            _ = try bobGroup.processMessage(provider: bobProvider, msg: upd.commit)
        }
        let ptOldA = try bobGroup.processMessage(provider: bobProvider, msg: oldCtA)
        XCTAssertEqual(String(data: try XCTUnwrap(ptOldA.content), encoding: .utf8), "old-a")

        for _ in 0..<5 {
            let upd = try aliceGroup.selfUpdate(provider: aliceProvider, sender: alice)
            try aliceGroup.mergePendingCommit(provider: aliceProvider)
            _ = try bobGroup.processMessage(provider: bobProvider, msg: upd.commit)
        }
        do {
            _ = try bobGroup.processMessage(provider: bobProvider, msg: oldCtB)
            XCTFail("Expected MlsError.NoPastEpochData")
        } catch let err as MlsError {
            guard case .NoPastEpochData = err else {
                return XCTFail("Expected NoPastEpochData, got \(err)")
            }
            XCTAssertEqual(MlsIncomingTrace.errorClass(err), "no_past_epoch_data")
            XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(err))
        }

        // 4. Future epoch -> MlsError.WrongEpoch (NOT terminal for future epoch).
        _ = try aliceGroup.selfUpdate(provider: aliceProvider, sender: alice)
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        let futureCt = try aliceGroup.createMessage(provider: aliceProvider, sender: alice, plaintext: Data("future".utf8))
        do {
            _ = try bobGroup.processMessage(provider: bobProvider, msg: futureCt)
            XCTFail("Expected MlsError.WrongEpoch")
        } catch let err as MlsError {
            guard case .WrongEpoch = err else {
                return XCTFail("Expected WrongEpoch, got \(err)")
            }
            XCTAssertEqual(MlsIncomingTrace.errorClass(err), "wrong_epoch")
            XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(err, localEpoch: 18, incomingEpoch: 19))
            XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(err, localEpoch: 18, incomingEpoch: 17))
        }

        // Non-terminal classifications: TooDistantInTheFuture & same-epoch/unbounded AeadDecryptionError;
        // strictly past-epoch AeadDecryptionError (localEpoch > incomingEpoch) is terminal.
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.TooDistantInTheFuture(message: "future")))
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.AeadDecryptionError(message: "aead")))
        XCTAssertFalse(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.AeadDecryptionError(message: "aead"), localEpoch: 39, incomingEpoch: 39))
        XCTAssertTrue(E2eeSelfHealingPolicy.isTerminalApplicationDecryptError(MlsError.AeadDecryptionError(message: "aead"), localEpoch: 39, incomingEpoch: 37))
        XCTAssertEqual(MlsIncomingTrace.errorClass(MlsError.TooDistantInTheFuture(message: "")), "too_distant_in_the_future")
        XCTAssertEqual(MlsIncomingTrace.errorClass(MlsError.AeadDecryptionError(message: "")), "aead_decryption_error")
    }

    func testDef5Chaos1OutOfOrderWsStorm100MessagesZeroTooDistant() {
        let scope = "team:proj:ios-chaos1"
        let scheduler = VirtualTimerScheduler()
        var escalations: [String] = []
        let gate = E2eeRealtimeGapGate<Int>(
            scheduleTimeout: { delay, block in scheduler.schedule(delay, block) },
            onGapEscalated: { s, _, reason in escalations.append("\(s):\(reason)") }
        )
        let ratchet = StrictRatchetModel(tolerance: 10)

        // Seed seq 1.
        XCTAssertEqual(gate.evaluateIncoming(routeCid: scope, scopeCid: scope, seq: 1, item: 1), .processNow)
        XCTAssertTrue(ratchet.process(1))
        _ = gate.recordContiguousSeq(routeCid: scope, scopeCid: scope, seq: 1)

        // Adversarial shuffled 2..100 with extreme skips (>15 and >50+) at the front.
        var storm = Array(2...100)
        // Deterministic Fisher-Yates shuffle.
        var seed: UInt64 = 20261211
        for i in stride(from: storm.count - 1, through: 1, by: -1) {
            seed = seed &* 6364136223846793005 &+ 1
            let j = Int(seed % UInt64(i + 1))
            storm.swapAt(i, j)
        }
        storm.removeAll { $0 == 95 || $0 == 20 || $0 == 100 }
        storm.insert(contentsOf: [95, 20, 100], at: 0)

        for seq in storm {
            switch gate.evaluateIncoming(routeCid: scope, scopeCid: scope, seq: UInt64(seq), item: seq) {
            case .processNow:
                XCTAssertTrue(ratchet.process(seq))
                _ = gate.recordContiguousSeq(routeCid: scope, scopeCid: scope, seq: UInt64(seq))
            case .holdReorder, .escalateSync, .deferLocked:
                break
            }
        }

        XCTAssertTrue(gate.isScopeGapLocked(scope))
        XCTAssertTrue(escalations.contains("\(scope):large_gap"))
        XCTAssertEqual(ratchet.tooDistantErrors, 0)

        // Sequential scope_sync drains DB 1..100 and unlocks scope.
        let nextStart = Int((gate.lastContiguousSeq(for: scope) ?? 0) + 1)
        for seq in nextStart...100 {
            XCTAssertTrue(ratchet.process(seq))
            _ = gate.recordContiguousSeq(routeCid: scope, scopeCid: scope, seq: UInt64(seq))
        }
        gate.unlockScope(scope)

        XCTAssertFalse(gate.isScopeGapLocked(scope))
        XCTAssertEqual(gate.lastContiguousSeq(for: scope), 100)
        XCTAssertEqual(ratchet.decryptedInOrder, Array(1...100))
        XCTAssertEqual(ratchet.tooDistantErrors, 0)
    }

    func testDef5Chaos2MicroReorder50msZeroSyncAndDropped25MsgsPlusTimeout() {
        let scope = "team:proj:ios-chaos2"
        let scheduler = VirtualTimerScheduler()
        var syncCalls = 0
        var reasons: [String] = []
        let gate = E2eeRealtimeGapGate<Int>(
            scheduleTimeout: { delay, block in scheduler.schedule(delay, block) },
            onGapEscalated: { _, _, reason in
                syncCalls += 1
                reasons.append(reason)
            }
        )
        let ratchet = StrictRatchetModel(tolerance: 10)

        func deliverWs(_ seq: Int) {
            switch gate.evaluateIncoming(routeCid: scope, scopeCid: scope, seq: UInt64(seq), item: seq) {
            case .processNow:
                XCTAssertTrue(ratchet.process(seq))
                let drained = gate.recordContiguousSeq(routeCid: scope, scopeCid: scope, seq: UInt64(seq))
                for held in drained {
                    deliverWs(held)
                }
            case .holdReorder, .escalateSync, .deferLocked:
                break
            }
        }

        // Part (a): Micro-reorder swap (#1, then #3 50ms before #2 -> 0 HTTP /sync!).
        deliverWs(1)
        deliverWs(3)
        XCTAssertEqual(gate.holdCount(for: scope), 1)
        XCTAssertEqual(syncCalls, 0)
        XCTAssertEqual(ratchet.decryptedInOrder, [1])

        scheduler.advance(by: 0.05) // 50ms < 250ms hold window
        deliverWs(2)
        XCTAssertEqual(syncCalls, 0)
        XCTAssertEqual(gate.microReorderHits, 1)
        XCTAssertEqual(gate.holdCount(for: scope), 0)
        XCTAssertEqual(ratchet.decryptedInOrder, [1, 2, 3])

        scheduler.advance(by: 0.5)
        XCTAssertEqual(syncCalls, 0)

        for seq in 4...24 { deliverWs(seq) }
        XCTAssertEqual(gate.lastContiguousSeq(for: scope), 24)
        XCTAssertEqual(syncCalls, 0)

        // Part (b): Drop 25 messages (#25..#49), pump #50 and #51 -> locks ratchet & escalates!
        deliverWs(50)
        XCTAssertTrue(gate.isScopeGapLocked(scope))
        XCTAssertEqual(syncCalls, 1)
        XCTAssertEqual(reasons.last, "large_gap")
        XCTAssertEqual(ratchet.maxProcessedGen, 24)

        deliverWs(51)
        XCTAssertEqual(syncCalls, 1)
        XCTAssertEqual(ratchet.maxProcessedGen, 24)

        // scope_sync recovers 25..50 sequentially.
        for seq in 25...50 {
            XCTAssertTrue(ratchet.process(seq))
            _ = gate.recordContiguousSeq(routeCid: scope, scopeCid: scope, seq: UInt64(seq))
        }
        gate.unlockScope(scope)

        // Buffered #51 now processes cleanly!
        deliverWs(51)
        XCTAssertEqual(ratchet.decryptedInOrder, Array(1...51))
        XCTAssertEqual(gate.lastContiguousSeq(for: scope), 51)
        XCTAssertEqual(ratchet.tooDistantErrors, 0)

        // Part (c): Small gap (#52 lost, #53 arrives) -> 250ms reorder timeout escalates!
        deliverWs(53)
        XCTAssertEqual(syncCalls, 1)
        XCTAssertFalse(gate.isScopeGapLocked(scope))
        scheduler.advance(by: 0.26)
        XCTAssertTrue(gate.isScopeGapLocked(scope))
        XCTAssertEqual(syncCalls, 2)
        XCTAssertEqual(gate.reorderTimeouts, 1)
        XCTAssertEqual(reasons.last, "reorder_timeout")
    }

    func testDef5Chaos3SigkillEpochBoundaryRecoveryAndSameEpochLkgSelfRescue() throws {
        // Part (a): SIGKILL across epoch boundary -> cached plaintext with exact SHA-256 hash
        // finalizes cleanly on MessageAlreadyConsumed, TooDistantInThePast, and NoPastEpochData,
        // while rejecting bad hash, WrongEpoch, and AeadDecryptionError!
        let ciphertext = Data("encrypted-epoch-boundary-payload".utf8)
        let exactHash = Data(SHA256.hash(data: ciphertext))
        let wrongHash = Data(SHA256.hash(data: Data("tampered".utf8)))

        XCTAssertTrue(E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
            error: MlsError.MessageAlreadyConsumed(message: "consumed"),
            cachedCiphertextHash: exactHash,
            ciphertext: ciphertext
        ))
        XCTAssertTrue(E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
            error: MlsError.TooDistantInThePast(message: "pruned"),
            cachedCiphertextHash: exactHash,
            ciphertext: ciphertext
        ))
        XCTAssertTrue(E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
            error: MlsError.NoPastEpochData(message: "rotated"),
            cachedCiphertextHash: exactHash,
            ciphertext: ciphertext
        ))
        XCTAssertFalse(E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
            error: MlsError.TooDistantInThePast(message: "pruned"),
            cachedCiphertextHash: wrongHash,
            ciphertext: ciphertext
        ))
        XCTAssertFalse(E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
            error: MlsError.AeadDecryptionError(message: "bad tag"),
            cachedCiphertextHash: exactHash,
            ciphertext: ciphertext
        ))
        XCTAssertFalse(E2eeApplicationReplayRecovery.canFinalizeFromCachedPlaintext(
            error: MlsError.WrongEpoch(message: "future"),
            cachedCiphertextHash: exactHash,
            ciphertext: ciphertext
        ))

        // Part (b): Same-epoch TooDistantInThePast automatic LKG rollback & sequential replay.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ios-chaos3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let owner = MlsLkgOwnerFence(
            userId: "ios-chaos-user",
            deviceId: "ios-chaos-dev",
            signerPubKeySha256: String(repeating: "a", count: 64),
            backendOrigin: "https://api-trieve.ermis.network",
            providerScope: String(repeating: "b", count: 64)
        )
        let store = MlsLkgBackupStore(directoryURL: dir, owner: owner)
        let cid = "team:proj:ios-chaos3"
        let groupId = Data([7, 8, 9, 10])
        let ratchet = StrictRatchetModel(tolerance: 128)

        for g in 1...10 { XCTAssertTrue(ratchet.process(g)) }
        let lkgCursor = MlsLkgCursorSnapshot(
            createdAt: "2026-12-11T00:00:10.000000Z",
            eventId: "00000000-0000-0000-0000-000000000010"
        )
        XCTAssertTrue(store.saveVerifiedSnapshot(
            cid: cid,
            groupId: groupId,
            providerPath: "/tmp/ios-openmls.sqlite",
            epoch: 6,
            outboundFence: 3,
            snapshotBytes: ratchet.snapshot(),
            cursor: lkgCursor,
            trigger: "batch_decrypt_commit"
        ))

        // Inject ratchet jump to gen 150 (pruning 11..21) -> gen 11 fails TooDistantInThePast!
        XCTAssertTrue(ratchet.process(150))
        XCTAssertFalse(ratchet.process(11))
        XCTAssertEqual(ratchet.tooDistantErrors, 1)

        // Outbound fence unchanged (3) -> LKG rollback restores gen 10 & cursor, sequential replay recovers 1..150!
        let rescued = store.restoreIfSafe(
            cid: cid,
            owner: owner,
            currentOutboundFence: 3,
            expectedGroupId: groupId
        ) { _, _, bytes in
            ratchet.restoreSnapshot(bytes)
        }
        XCTAssertTrue(rescued.restored)
        XCTAssertEqual(rescued.decision, .allowed)
        XCTAssertEqual(rescued.epoch, 6)
        XCTAssertEqual(rescued.cursor, lkgCursor)
        XCTAssertEqual(ratchet.maxProcessedGen, 10)

        for g in 11...150 {
            XCTAssertTrue(ratchet.process(g))
        }
        XCTAssertEqual(Set(ratchet.decryptedInOrder), Set(1...150))

        // Outbound fence advanced (3 -> 4) -> rollback MUST be rejected (0% AEAD nonce reuse!).
        let blocked = store.restoreIfSafe(
            cid: cid,
            owner: owner,
            currentOutboundFence: 4,
            expectedGroupId: groupId
        ) { _, _, bytes in
            ratchet.restoreSnapshot(bytes)
        }
        XCTAssertFalse(blocked.restored)
        XCTAssertEqual(blocked.decision, .outboundFenceAdvanced)
    }
}
