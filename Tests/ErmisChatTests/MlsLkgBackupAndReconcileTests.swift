import XCTest
@testable import ErmisChat

final class MlsLkgBackupAndReconcileTests: XCTestCase {

    private func sampleOwner(
        userId: String = "user-a",
        deviceId: String = "ios-dev-1",
        signer: String = String(repeating: "a", count: 64),
        origin: String = "https://api-trieve.ermis.network",
        providerScope: String = String(repeating: "b", count: 64)
    ) -> MlsLkgOwnerFence {
        MlsLkgOwnerFence(
            userId: userId,
            deviceId: deviceId,
            signerPubKeySha256: signer,
            backendOrigin: origin,
            providerScope: providerScope
        )
    }

    private func sampleDispatchedIntent(
        uuid: String = UUID().uuidString.lowercased(),
        phase: MlsSendIntent.Phase = .dispatched,
        reconcileUnknownCount: Int = 0,
        reconcileUnknownFirstAtMs: Int64? = nil,
        reconcileFallbackAttempted: Bool = false
    ) -> MlsSendIntent {
        MlsSendIntent(
            version: 1,
            uuid: uuid,
            owner: "owner-a",
            cid: "team:project:reconcile-test",
            scope: String(repeating: "1", count: 64),
            groupId: Data([1, 2, 3, 4]),
            generation: 0,
            providerId: String(repeating: "2", count: 64),
            payload: Data("{\"text\":\"hi\"}".utf8),
            aad: Data(),
            originalEnvelope: Data("{\"message\":{\"cid\":\"team:project:reconcile-test\"}}".utf8),
            phase: phase,
            ciphertext: Data([9, 8, 7, 6]),
            epoch: 3,
            wireEnvelope: Data("{\"message\":{\"id\":\"\(uuid)\"}}".utf8),
            revision: 2,
            nativeSealed: true,
            nativeRetired: false,
            editMessageId: nil,
            editBaseCiphertextHash: nil,
            reconcileUnknownCount: reconcileUnknownCount,
            reconcileUnknownFirstAtMs: reconcileUnknownFirstAtMs,
            reconcileFallbackAttempted: reconcileFallbackAttempted
        )
    }

    func testLkgBackupWriteVerifyOwnerFenceChecksumAndOutboundFence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lkg-ios-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let owner = sampleOwner()
        let store = MlsLkgBackupStore(directoryURL: dir, owner: owner)
        let cid = "team:project:lkg-ios-01"
        let groupId = Data([10, 20, 30, 40])
        let snapshot = Data("{\"groupData\":[{\"providerVersion\":1,\"dataType\":\"state\",\"groupData\":\"AQID\"}]}".utf8)
        let cursor = MlsLkgCursorSnapshot(
            createdAt: "2026-12-10T10:00:00.000000Z",
            eventId: "00000000-0000-0000-0000-000000000099"
        )

        XCTAssertTrue(store.saveVerifiedSnapshot(
            cid: cid,
            groupId: groupId,
            providerPath: "/tmp/openmls.sqlite",
            epoch: 9,
            outboundFence: 4,
            snapshotBytes: snapshot,
            cursor: cursor,
            trigger: "commit_merged",
            nowMs: 1_700_000_000_000
        ))

        // Owner-fence mismatch MUST reject rollback.
        let wrongOrigin = store.restoreIfSafe(
            cid: cid,
            owner: sampleOwner(origin: "https://evil.invalid"),
            currentOutboundFence: 4,
            expectedGroupId: groupId
        ) { _, _, _ in true }
        XCTAssertFalse(wrongOrigin.restored)
        XCTAssertEqual(wrongOrigin.decision, .ownerFenceMismatch)

        let wrongSigner = store.restoreIfSafe(
            cid: cid,
            owner: sampleOwner(signer: String(repeating: "f", count: 64)),
            currentOutboundFence: 4,
            expectedGroupId: groupId
        ) { _, _, _ in true }
        XCTAssertFalse(wrongSigner.restored)
        XCTAssertEqual(wrongSigner.decision, .ownerFenceMismatch)

        // Advanced outbound fence MUST block rollback (0% AEAD nonce reuse).
        let advancedFence = store.restoreIfSafe(
            cid: cid,
            owner: owner,
            currentOutboundFence: 5,
            expectedGroupId: groupId
        ) { _, _, _ in true }
        XCTAssertFalse(advancedFence.restored)
        XCTAssertEqual(advancedFence.decision, .outboundFenceAdvanced)

        // Exact owner + checksum + groupId + outboundFence succeeds and returns LKG cursor.
        var appliedData: Data?
        let restored = store.restoreIfSafe(
            cid: cid,
            owner: owner,
            currentOutboundFence: 4,
            expectedGroupId: groupId
        ) { _, _, bytes in
            appliedData = bytes
            return true
        }
        XCTAssertTrue(restored.restored)
        XCTAssertEqual(restored.decision, .allowed)
        XCTAssertEqual(restored.epoch, 9)
        XCTAssertEqual(restored.trigger, "commit_merged")
        XCTAssertEqual(restored.cursor, cursor)
        XCTAssertEqual(appliedData, snapshot)

        // Corrupting the LKG file checksum MUST reject cleanly.
        let url = store.activeFileURL(for: cid)
        let text = try String(contentsOf: url, encoding: .utf8)
        let bad = text.replacingOccurrences(of: MlsLkgBackupStore.sha256Hex(snapshot), with: String(repeating: "0", count: 64))
        try Data(bad.utf8).write(to: url)
        let corrupted = store.restoreIfSafe(
            cid: cid,
            owner: owner,
            currentOutboundFence: 4,
            expectedGroupId: groupId
        ) { _, _, _ in true }
        XCTAssertFalse(corrupted.restored)
        XCTAssertEqual(corrupted.decision, .checksumMismatch)
    }

    func testMobileReconcile503PolicyAndStoreCasTransitions() throws {
        let now: Int64 = 1_700_000_200_000
        let err503 = ErmisApiError(type: .serviceUnavailable, statusCode: 503, message: "message_delivery_unknown")
        XCTAssertTrue(E2eeReconcile503Policy.isReconcileDeliveryUnknown503(err503))

        // Below threshold -> stay read-only reconcile.
        let count2 = sampleDispatchedIntent(reconcileUnknownCount: 2, reconcileUnknownFirstAtMs: now - 30_000)
        XCTAssertFalse(E2eeReconcile503Policy.shouldAttemptIdempotentFallback(count2, nowMs: now, isOnline: true))

        // Threshold count >= 3 OR (count >= 2 && elapsed >= 120s) -> allow 1 bounded fallback when online & dispatched.
        let count3 = sampleDispatchedIntent(reconcileUnknownCount: 3, reconcileUnknownFirstAtMs: now - 10_000)
        XCTAssertTrue(E2eeReconcile503Policy.shouldAttemptIdempotentFallback(count3, nowMs: now, isOnline: true))
        XCTAssertFalse(E2eeReconcile503Policy.shouldAttemptIdempotentFallback(count3, nowMs: now, isOnline: false))

        let aged2 = sampleDispatchedIntent(reconcileUnknownCount: 2, reconcileUnknownFirstAtMs: now - 125_000)
        XCTAssertTrue(E2eeReconcile503Policy.shouldAttemptIdempotentFallback(aged2, nowMs: now, isOnline: true))

        // User-canceled intent MUST NOT send fallback POST; must retire cleanly instead.
        let canceled = sampleDispatchedIntent(phase: .canceledDispatched, reconcileUnknownCount: 3)
        XCTAssertFalse(E2eeReconcile503Policy.shouldAttemptIdempotentFallback(canceled, nowMs: now, isOnline: true))
        XCTAssertTrue(E2eeReconcile503Policy.shouldRetireCanceledAfterUnknown(canceled, nowMs: now))

        // Post-fallback cap >= 5 or >= 600s -> retire cleanly.
        let postFallback = sampleDispatchedIntent(
            reconcileUnknownCount: 4,
            reconcileUnknownFirstAtMs: now - 30_000,
            reconcileFallbackAttempted: true
        )
        XCTAssertFalse(E2eeReconcile503Policy.shouldAttemptIdempotentFallback(postFallback, nowMs: now, isOnline: true))
        XCTAssertFalse(E2eeReconcile503Policy.shouldRetireExhausted(postFallback, nowMs: now))

        var capHit = postFallback
        capHit.reconcileUnknownCount = 5
        XCTAssertTrue(E2eeReconcile503Policy.shouldRetireExhausted(capHit, nowMs: now))

        // Verify SQLite MlsSendIntentStore CAS monotonic tracking & safe retirement.
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("intent-503-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }
        let store = try MlsSendIntentStore(url: dbURL)
        let uuid = UUID().uuidString.lowercased()
        var record = MlsSendIntent(
            version: 1,
            uuid: uuid,
            owner: "owner-a",
            cid: "team:project:reconcile-test",
            scope: String(repeating: "1", count: 64),
            groupId: Data([1, 2, 3, 4]),
            generation: 0,
            providerId: String(repeating: "2", count: 64),
            payload: Data("{\"text\":\"hi\"}".utf8),
            aad: Data(),
            originalEnvelope: Data("{\"message\":{\"cid\":\"team:project:reconcile-test\"}}".utf8),
            phase: .unsealed,
            ciphertext: nil,
            epoch: nil,
            wireEnvelope: nil,
            revision: 0
        )
        record = try store.save(record, replacing: nil, assertCurrent: {})
        var sealed = record
        sealed.phase = .sealed
        sealed.ciphertext = Data([9, 8, 7, 6])
        sealed.epoch = 3
        sealed.wireEnvelope = Data("{\"message\":{\"id\":\"\(uuid)\"}}".utf8)
        sealed.nativeSealed = true
        sealed.revision += 1
        record = try store.save(sealed, replacing: record, assertCurrent: {})

        var dispatched = record
        dispatched.phase = .dispatched
        dispatched.revision += 1
        record = try store.save(dispatched, replacing: record, assertCurrent: {})

        // Increment reconcileUnknownCount monotonically 1 -> 2 -> 3.
        for expectedCount in 1...3 {
            var next = record
            next.reconcileUnknownCount = expectedCount
            next.reconcileUnknownFirstAtMs = next.reconcileUnknownFirstAtMs ?? now
            next.revision += 1
            record = try store.save(next, replacing: record, assertCurrent: {})
            XCTAssertEqual(record.reconcileUnknownCount, expectedCount)
        }

        // Mark fallback attempted via CAS.
        var fallback = record
        fallback.reconcileFallbackAttempted = true
        fallback.revision += 1
        record = try store.save(fallback, replacing: record, assertCurrent: {})
        XCTAssertTrue(record.reconcileFallbackAttempted)

        // Retire cleanly via allowServerRejectionCancel.
        var retired = record
        retired.phase = .canceled
        retired.revision += 1
        record = try store.save(retired, replacing: record, allowServerRejectionCancel: true, assertCurrent: {})
        XCTAssertEqual(record.phase, .canceled)
    }

    func testFastForegroundAutoHealPolicy() {
        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 0, isForeground: true), 1.5)
        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 1, isForeground: true), 5)
        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 2, isForeground: true), 15)
        XCTAssertNil(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 3, isForeground: true))

        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 0, isForeground: false), 3)
        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 1, isForeground: false), 10)
        XCTAssertEqual(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 2, isForeground: false), 30)
        XCTAssertNil(E2eeSelfHealingPolicy.nextAutoHealDelay(attemptsCompleted: 3, isForeground: false))

        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.manualInterventionRequired))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.clientUpgradeRequired))
    }
}
