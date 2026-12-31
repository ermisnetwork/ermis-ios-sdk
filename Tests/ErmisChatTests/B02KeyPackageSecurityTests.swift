//
// Copyright 2025 Ermis Inc.
//

import Foundation
import CoreData
import CryptoKit
import XCTest
import open_mls_ios
@testable import ErmisChat

final class B02KeyPackageSecurityTests: XCTestCase {

    // MARK: - 1. Structured ErrorPayload / ErmisApiError decoding & exact reason classification

    func testBellboy403And409ErrorPayloadsDecodeWithoutErmisCodeAndClassifyStrictly() throws {
        let json403 = #"{"reason":"mls_device_unauthorized","message":"Device registration revoked"}"#.data(using: .utf8)!
        let payload403 = try JSONDecoder.default.decode(ErmisErrorPayload.self, from: json403)
        XCTAssertEqual(payload403.ermisCode, -1)
        XCTAssertEqual(payload403.reason, "mls_device_unauthorized")
        let err403 = ErmisApiError(payload: payload403, httpStatusCode: 403)
        XCTAssertTrue(KeyPackageIdempotency.isMlsDeviceUnauthorized(err403))
        XCTAssertTrue(E2eeMlsRebootstrapFailureClassifier.isMlsDeviceUnauthorized(ClientError(with: err403)))
        XCTAssertEqual(
            E2eeMlsRebootstrapFailureClassifier.readiness(for: ClientError(with: err403)),
            .manualInterventionRequired
        )

        // Negative fixture: unrelated 403 mentioning token in freeform message MUST NOT trigger terminal fence!
        let unrelatedJson403 = #"{"reason":"permission_denied","message":"diagnostic mentions mls_device_unauthorized"}"#.data(using: .utf8)!
        let unrelated403 = ErmisApiError(
            payload: try JSONDecoder.default.decode(ErmisErrorPayload.self, from: unrelatedJson403),
            httpStatusCode: 403
        )
        XCTAssertFalse(KeyPackageIdempotency.isMlsDeviceUnauthorized(unrelated403))
        XCTAssertNotEqual(E2eeMlsRebootstrapFailureClassifier.readiness(for: unrelated403), .manualInterventionRequired)

        // Near-match suffix MUST NOT trigger terminal fence
        let suffix403 = ErmisApiError(type: .noPermission, statusCode: 403, message: "denied", reason: "mls_device_unauthorized_v2")
        XCTAssertFalse(KeyPackageIdempotency.isMlsDeviceUnauthorized(suffix403))

        // 409 replay_unavailable vs 409 conflict
        let json409Replay = #"{"reason":"key_package_idempotency_replay_unavailable","message":"expired"}"#.data(using: .utf8)!
        let err409Replay = ErmisApiError(
            payload: try JSONDecoder.default.decode(ErmisErrorPayload.self, from: json409Replay),
            httpStatusCode: 409
        )
        XCTAssertTrue(KeyPackageIdempotency.isReplayUnavailable409(err409Replay))
        XCTAssertFalse(KeyPackageIdempotency.isDefinitePreCommitRejection(err409Replay))

        let json409Conflict = #"{"reason":"key_package_idempotency_conflict","message":"mismatch"}"#.data(using: .utf8)!
        let err409Conflict = ErmisApiError(
            payload: try JSONDecoder.default.decode(ErmisErrorPayload.self, from: json409Conflict),
            httpStatusCode: 409
        )
        XCTAssertFalse(KeyPackageIdempotency.isReplayUnavailable409(err409Conflict))
        XCTAssertTrue(KeyPackageIdempotency.isDefinitePreCommitRejection(err409Conflict))

        // Negative fixture: unrelated 409 with diagnostic text containing token MUST NOT trigger replay_unavailable
        let unrelated409 = ErmisApiError(
            type: .unknown,
            statusCode: 409,
            message: "key_package_idempotency_replay_unavailable in text only",
            reason: "other_conflict"
        )
        XCTAssertFalse(KeyPackageIdempotency.isReplayUnavailable409(unrelated409))
    }

    // MARK: - 2. Wire payload serialization & legacy compatibility

    func testConsumePayloadsSerializeFrozenContractAndPreserveLegacyDefaults() throws {
        let upperProj = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        let lowerProj = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let key = KeyPackageIdempotency.generateUuidV7(unixMs: 1_770_000_000_000)

        // /v1/e2ee/channels/{type}/{id}/key_packages (enable_e2ee, omitted target_user_ids)
        let enableBody = ConsumeKeyPackagesRequestBody(
            targetUserIds: [],
            purpose: .enableE2ee,
            projectId: upperProj,
            idempotencyKey: key
        )
        let enableJson = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(enableBody)) as? [String: Any]
        )
        XCTAssertNil(enableJson["target_user_ids"])
        XCTAssertEqual(enableJson["purpose"] as? String, "enable_e2ee")
        XCTAssertEqual(enableJson["project_id"] as? String, lowerProj)
        XCTAssertEqual(enableJson["idempotency_key"] as? String, key)

        // Legacy omitted-purpose channel request preserves conservative omitted purpose!
        let legacyByCid = ConsumeKeyPackagesRequestBody(targetUserIds: [], purpose: nil, projectId: "not-a-uuid", idempotencyKey: key)
        let legacyByCidJson = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(legacyByCid)) as? [String: Any]
        )
        XCTAssertNil(legacyByCidJson["purpose"])
        XCTAssertNil(legacyByCidJson["project_id"])
        XCTAssertEqual(legacyByCidJson["idempotency_key"] as? String, key)

        // /v1/e2ee/key_packages/batch typed + legacy init(userIds:)
        let legacyBatch = ConsumeKeyPackagesBatchRequestBody(userIds: ["alice", "bob"])
        let legacyBatchJson = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(legacyBatch)) as? [String: Any]
        )
        XCTAssertEqual(legacyBatchJson["user_ids"] as? [String], ["alice", "bob"])
        XCTAssertNil(legacyBatchJson["purpose"])
        XCTAssertNil(legacyBatchJson["count_per_device"])

        let topicBatch = ConsumeKeyPackagesBatchRequestBody(
            userIds: ["alice", "bob"],
            purpose: .createGatedTopic,
            cid: "topic:\(lowerProj):t1",
            parentCid: "team:\(lowerProj):p1",
            countPerDevice: 1,
            projectId: upperProj,
            idempotencyKey: key
        )
        let topicBatchJson = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(topicBatch)) as? [String: Any]
        )
        XCTAssertEqual(topicBatchJson["purpose"] as? String, "create_gated_topic")
        XCTAssertNil(topicBatchJson["cid"], "B02-IOS-04: create_gated_topic MUST omit wire cid when parent_cid is supplied")
        XCTAssertEqual(topicBatchJson["parent_cid"] as? String, "team:\(lowerProj):p1")
        XCTAssertNil(topicBatchJson["count_per_device"], "count_per_device <= 1 must be omitted")
        XCTAssertEqual(topicBatchJson["project_id"] as? String, lowerProj)
        XCTAssertEqual(topicBatchJson["idempotency_key"] as? String, key)

        // Sibling-only Welcome targets MUST serialize explicit [currentUserId] (never nil/omitted!)
        let siblingTargets = KeyPackageIdempotency.resolveEnableWelcomeTargetUserIds(
            coveredUserIds: ["creator-1"],
            hasNonEmptyWelcome: true
        )
        XCTAssertEqual(siblingTargets, ["creator-1"])
        let enableReq = EnableEncryptionRequestBody(
            commit: Data([1, 2, 3]),
            welcome: Data([4, 5, 6]),
            ratchetTree: Data([7, 8]),
            epoch: 0,
            groupInfo: Data([9, 10]),
            welcomeTargetUserIds: siblingTargets
        )
        let enableReqJson = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(enableReq)) as? [String: Any]
        )
        XCTAssertEqual(enableReqJson["welcome_target_user_ids"] as? [String], ["creator-1"])

        // No-Welcome deferred solo enable omits welcome & welcome_target_user_ids
        XCTAssertNil(
            KeyPackageIdempotency.resolveEnableWelcomeTargetUserIds(
                coveredUserIds: [],
                hasNonEmptyWelcome: false
            )
        )
    }

    // MARK: - 3. RFC 9562 UUIDv7 generation

    func testUuidV7Rfc9562LayoutAndMonotonicity() {
        let t1: Int64 = 1_770_000_000_000
        let t2: Int64 = 1_770_000_005_000
        let k1 = KeyPackageIdempotency.generateUuidV7(unixMs: t1)
        let k2 = KeyPackageIdempotency.generateUuidV7(unixMs: t2)
        XCTAssertEqual(k1, k1.lowercased())
        XCTAssertEqual(k1.count, 36)
        let parts1 = k1.split(separator: "-")
        XCTAssertEqual(parts1.count, 5)
        XCTAssertTrue(parts1[2].hasPrefix("7"), "version nibble must be 7: \(k1)")
        XCTAssertTrue(["8", "9", "a", "b"].contains(String(parts1[3].prefix(1))), "variant must be RFC 9562 10xx: \(k1)")
        XCTAssertLessThan(k1, k2)
    }

    // MARK: - 4. MlsKeyPackageWorkStore retained_device_unauthorized persistence (B02-AND-02 parity)

    func testWorkStorePersistsAndReloadsRetainedDeviceUnauthorized() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("b02-work-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = MlsKeyPackageWorkStore(root: tmpDir, scope: "alice|dev-1|signer-1")
        let initial = try store.read()
        var next = initial
        next.upload = MlsKeyPackageUploadJob(
            id: UUID().uuidString.lowercased(),
            status: "retained_device_unauthorized",
            createdAt: 1_770_000_000,
            bytes: [Data([1, 2, 3, 4])],
            refs: [Data(repeating: 0xab, count: 32)],
            attempts: 1,
            retryAt: 1_770_000_030,
            generationVersion: 1,
            batchSize: 1,
            nativeProviderId: String(repeating: "a", count: 64)
        )
        let saved = try store.write(expected: initial, next: next)
        XCTAssertEqual(saved.upload?.status, "retained_device_unauthorized")

        let reloadedStore = MlsKeyPackageWorkStore(root: tmpDir, scope: "alice|dev-1|signer-1")
        let reloaded = try reloadedStore.read()
        XCTAssertEqual(reloaded.upload?.status, "retained_device_unauthorized")
        XCTAssertEqual(reloaded.upload?.bytes, [Data([1, 2, 3, 4])])
    }

    // MARK: - 5. KeyPackageConsumeIdempotencyCoordinator (TTL, concurrent in-flight, B02-AND-05, 256 cap, exact abandon)

    func testIdempotencyCoordinatorOverlappingRetireAmbiguousTtlCapacityAndExactAbandon() {
        var now: Int64 = 1_770_000_000_000
        let coord = KeyPackageConsumeIdempotencyCoordinator(nowMs: { now })
        let scope = coord.buildScopeKey(
            userId: "alice",
            deviceId: "dev-1",
            projectId: "p1",
            endpoint: "by_cid",
            purpose: .enableE2ee,
            cid: "team:p1:alpha",
            targets: []
        )

        // Overlapping A + B; A commits & retires while B is still in flight; B times out at +10s!
        guard case .key(let kA) = coord.acquireKey(scopeKey: scope, cid: "team:p1:alpha"),
              case .key(let kB) = coord.acquireKey(scopeKey: scope, cid: "team:p1:alpha") else {
            XCTFail("Expected keys for A and B")
            return
        }
        XCTAssertEqual(kA, kB)
        coord.markCommitted(scopeKey: scope, expectedKey: kA)
        coord.retireKey(scopeKey: scope, expectedKey: kA) // sets pendingRetireWhenIdle while B in flight
        now += 10_000
        coord.recordError(
            scopeKey: scope,
            expectedKey: kB,
            error: URLError(.timedOut),
            consumedOnServer: false
        )
        // B02-AND-05: Overlapping timeout MUST cancel pendingRetireWhenIdle and keep kA through +70s!
        now += 55_000 // t = +65s (past A's +60s, within B's +70s!)
        XCTAssertEqual(coord.acquireKey(scopeKey: scope, cid: "team:p1:alpha"), .key(kA))
        coord.recordError(scopeKey: scope, expectedKey: kA, error: ErmisApiError(type: .noPermission, statusCode: 403, message: "denied"))
        // Backward clock jump MUST NOT expire!
        now -= 20_000
        XCTAssertEqual(coord.acquireKey(scopeKey: scope, cid: "team:p1:alpha"), .key(kA))
        coord.markCommitted(scopeKey: scope, expectedKey: kA)

        // Exact scope/CID abandon (B02-RS-14): blank ignored, prefix sibling preserved!
        let scopeAlpha2 = coord.buildScopeKey(userId: "alice", deviceId: "dev-1", projectId: "p1", endpoint: "by_cid", purpose: .enableE2ee, cid: "team:p1:alpha-2", targets: [])
        guard case .key(let k2) = coord.acquireKey(scopeKey: scopeAlpha2, cid: "team:p1:alpha-2") else {
            XCTFail("Expected key for alpha-2"); return
        }
        coord.markCommitted(scopeKey: scopeAlpha2, expectedKey: k2)
        coord.abandon(cidOrScope: "")
        coord.abandon(cidOrScope: "   ")
        XCTAssertEqual(coord.activeSize, 2)
        coord.abandon(cidOrScope: "team:p1:alpha")
        XCTAssertEqual(coord.activeSize, 1)
        XCTAssertEqual(coord.acquireKey(scopeKey: scopeAlpha2, cid: "team:p1:alpha-2"), .key(k2))
        coord.markCommitted(scopeKey: scopeAlpha2, expectedKey: k2)

        // 256 capacity cap refuses 257th without evicting live entries
        coord.clear()
        for i in 0..<KeyPackageConsumeIdempotencyCoordinator.maxEntries {
            let s = coord.buildScopeKey(userId: "alice", deviceId: "d", projectId: "p", endpoint: "batch", purpose: .createTeam, cid: "team:\(i)", targets: ["u\(i)"])
            guard case .key(let ki) = coord.acquireKey(scopeKey: s, cid: "team:\(i)") else {
                XCTFail("Expected admission for \(i)"); return
            }
            coord.recordError(scopeKey: s, expectedKey: ki, error: URLError(.timedOut))
        }
        let overflowScope = coord.buildScopeKey(userId: "alice", deviceId: "d", projectId: "p", endpoint: "batch", purpose: .createTeam, cid: "team:overflow", targets: ["u-ov"])
        XCTAssertEqual(coord.acquireKey(scopeKey: overflowScope, cid: "team:overflow"), .capacityExceeded)
        XCTAssertEqual(coord.activeSize, KeyPackageConsumeIdempotencyCoordinator.maxEntries)
    }

    // MARK: - 6. Real OpenMLS competing GroupInfo + epoch-2 External Join verification (B02-AND-09 & B02-AND-10)

    func testRealOpenMlsGroupInfoVerifierRejectsCompetingSameCidAndAcceptsOwnEpoch2() throws {
        let cid = "messaging:11111111-1111-1111-1111-111111111111:dm-race"

        // Creator A builds epoch-0 -> staged epoch-1 GroupInfo
        let providerA = Provider()
        let identityA = try Identity(provider: providerA, userId: "alice")
        let groupA = try Group.createWithCid(provider: providerA, founder: identityA, cid: cid)
        let bundleA = try groupA.selfUpdate(provider: providerA, sender: identityA)
        let groupInfoA = try XCTUnwrap(bundleA.groupInfo)

        // Competing Creator B builds an independent group for the EXACT SAME CID (identical GroupId bytes!)
        let providerB = Provider()
        let identityB = try Identity(provider: providerB, userId: "bob")
        let groupB = try Group.createWithCid(provider: providerB, founder: identityB, cid: cid)
        let bundleB = try groupB.selfUpdate(provider: providerB, sender: identityB)
        let groupInfoB = try XCTUnwrap(bundleB.groupInfo)

        XCTAssertNotEqual(groupInfoA, groupInfoB)

        // 1. Exact epoch-1 match with Bellboy's real generation-0 `serverGroupId: nil` -> acceptedEpoch1!
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: groupInfoA,
                serverGroupId: nil,
                serverEpoch: 1,
                serverGroupGeneration: 0,
                isStale: false,
                expectedGroupInfo: groupInfoA
            ),
            .acceptedEpoch1
        )

        // 2. Competing creator B at epoch 1 (SAME GroupId bytes, different GroupInfo!) -> provenCompetingWinner!
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: groupInfoB,
                serverGroupId: nil,
                serverEpoch: 1,
                serverGroupGeneration: 0,
                isStale: false,
                expectedGroupInfo: groupInfoA
            ),
            .provenCompetingWinner
        )

        // 3. Peer C joins Creator A's accepted epoch-1 group via real External Join -> epoch 2!
        let providerC = Provider()
        let identityC = try Identity(provider: providerC, userId: "carol")
        let joinC = try joinExternalWithPolicy(
            provider: providerC,
            identity: identityC,
            groupInfo: groupInfoA,
            ratchetTree: nil,
            allowExpiredTreeLeaves: false
        )
        let groupInfoA_Epoch2 = try joinC.group.exportGroupInfo(
            provider: providerC,
            sender: identityC,
            withRatchetTree: true
        )

        // Creator A reconciles against epoch-2 GroupInfo (with Bellboy gen-0 nil group_id) -> acceptedAdvancedEpoch!
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: groupInfoA_Epoch2,
                serverGroupId: nil,
                serverEpoch: 2,
                serverGroupGeneration: 0,
                isStale: false,
                expectedGroupInfo: groupInfoA
            ),
            .acceptedAdvancedEpoch
        )

        // Competing Creator B checks against Creator A's epoch-2 GroupInfo -> MUST NOT accept!
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: groupInfoA_Epoch2,
                serverGroupId: nil,
                serverEpoch: 2,
                serverGroupGeneration: 0,
                isStale: false,
                expectedGroupInfo: groupInfoB
            ),
            .pending
        )

        // Tampered GroupInfo signature (flip last byte of signature!) MUST fail cryptographic verification -> pending!
        var tamperedSig = groupInfoA_Epoch2
        tamperedSig[tamperedSig.count - 1] ^= 0xFF
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: tamperedSig,
                serverGroupId: nil,
                serverEpoch: 2,
                serverGroupGeneration: 0,
                isStale: false,
                expectedGroupInfo: groupInfoA
            ),
            .pending
        )

        // Superseding generation (groupGeneration > 0) MUST return .pending (never destructive delete!)
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: groupInfoA_Epoch2,
                serverGroupId: Data(cid.utf8),
                serverEpoch: 2,
                serverGroupGeneration: 1,
                isStale: false,
                expectedGroupInfo: groupInfoA
            ),
            .pending
        )

        // Stale or malformed GroupInfo -> pending (fail closed!)
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: Data("malformed-tls".utf8),
                serverGroupId: nil,
                serverEpoch: 1,
                serverGroupGeneration: 0,
                isStale: false,
                expectedGroupInfo: groupInfoA
            ),
            .pending
        )
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: groupInfoA,
                serverGroupId: nil,
                serverEpoch: 1,
                serverGroupGeneration: 0,
                isStale: true,
                expectedGroupInfo: groupInfoA
            ),
            .pending
        )
    }

    // MARK: - 7. Durable terminal 403 mls_device_unauthorized fence (B2-42 / B02-AND-03 parity)

    func testTerminalDeviceUnauthorizedStoreSurvivesRecreationAndFailsClosedOnCorruption() {
        let suiteName = "b02.terminal.fence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let cid = "team:11111111-1111-1111-1111-111111111111:room-b242"
        let store1 = E2eeMlsTerminalDeviceUnauthorizedStore(defaults: defaults)
        XCTAssertFalse(store1.isFenced(userId: "alice", deviceId: "dev-1", cid: cid))

        store1.mark(userId: "alice", deviceId: "dev-1", cid: cid, operationId: "op-1")
        XCTAssertTrue(store1.isFenced(userId: "alice", deviceId: "dev-1", cid: cid))
        // Different device or CID is NOT fenced
        XCTAssertFalse(store1.isFenced(userId: "alice", deviceId: "dev-2", cid: cid))
        XCTAssertFalse(store1.isFenced(userId: "alice", deviceId: "dev-1", cid: "team:other"))

        // Clear in-memory cache (simulating project switch / restart) -> durable fence MUST survive!
        store1.clearInMemoryOnly()
        let store2 = E2eeMlsTerminalDeviceUnauthorizedStore(defaults: defaults)
        XCTAssertTrue(store2.isFenced(userId: "alice", deviceId: "dev-1", cid: cid))
        XCTAssertEqual(store2.loadRecord(userId: "alice", deviceId: "dev-1", cid: cid)?.operationId, "op-1")

        // Corrupt persisted bytes -> MUST fail closed (`true`)!
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("ermis_mls_terminal_device_unauthorized_v1:") {
            defaults.set(Data("{corrupt".utf8), forKey: key)
        }
        let store3 = E2eeMlsTerminalDeviceUnauthorizedStore(defaults: defaults)
        XCTAssertTrue(store3.isFenced(userId: "alice", deviceId: "dev-1", cid: cid))

        // Explicit authorized clear removes durable fence
        store3.clear(userId: "alice", deviceId: "dev-1", cid: cid)
        let store4 = E2eeMlsTerminalDeviceUnauthorizedStore(defaults: defaults)
        XCTAssertFalse(store4.isFenced(userId: "alice", deviceId: "dev-1", cid: cid))
    }

    // MARK: - 8. MlsBootstrapOperationCoordinator single-flight, stale token, and retry preservation

    func testBootstrapCoordinatorSingleFlightStaleTokenAndRetryPreservation() {
        let coord = MlsBootstrapOperationCoordinator()
        let scope = MlsBootstrapOperationCoordinator.ScopeKey(
            userId: "alice",
            deviceId: "dev-1",
            projectId: "11111111-1111-1111-1111-111111111111",
            targetKey: "enable:team:room-1"
        )
        guard let token1 = coord.tryBegin(scope: scope) else {
            XCTFail("Expected token1"); return
        }
        XCTAssertTrue(coord.isOwner(token1))
        // Overlapping attempt rejected
        XCTAssertNil(coord.tryBegin(scope: scope))

        // Record transmission #1
        XCTAssertTrue(
            coord.recordStagedTransmission(
                token: token1,
                cid: "team:room-1",
                kpScopeKey: "scope-1",
                idempotencyKey: "key-1",
                payload: "req-1",
                expectedGroupInfo: Data([1, 2, 3]),
                expectedGroupId: Data("team:room-1".utf8)
            )
        )
        // Ambiguous failure preserves staged bootstrap (returns false -> DO NOT delete local group!)
        XCTAssertFalse(coord.handleTransmissionFailure(token1, isDefinitePreCommit4xx: false))
        XCTAssertTrue(coord.hasStaged(scope: scope))

        // Staged retry #2 -> even a 400 on retry returns false -> NEVER delete potentially accepted group!
        guard let token2 = coord.tryBegin(scope: scope) else {
            XCTFail("Expected token2"); return
        }
        let staged2 = coord.recordStagedRetry(token2)
        XCTAssertEqual(staged2?.transmittedCount, 2)
        XCTAssertFalse(coord.handleTransmissionFailure(token2, isDefinitePreCommit4xx: true))
        XCTAssertTrue(coord.hasStaged(scope: scope))

        // Stale token after clearInMemoryState() MUST fail isOwner() BEFORE any native mutation!
        guard let token3 = coord.tryBegin(scope: scope) else {
            XCTFail("Expected token3"); return
        }
        coord.clearInMemoryState()
        XCTAssertFalse(coord.isOwner(token3))
        XCTAssertFalse(coord.complete(token3))
        XCTAssertFalse(
            coord.recordStagedTransmission(
                token: token3,
                cid: "team:room-1",
                kpScopeKey: "scope-1",
                idempotencyKey: "key-1",
                payload: "stale",
                expectedGroupInfo: Data([9]),
                expectedGroupId: Data([9])
            )
        )
    }

    // MARK: - 9. Round 2 Production Lifecycle Tests (B02-IOS-01 .. B02-IOS-08 + B02-RS-21 parity)

    private final class B02SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class B02MockAPIClient: APIClient {
        let lock = NSLock()
        var consumeBatchBodies: [ConsumeKeyPackagesBatchRequestBody] = []
        var consumeEnableCount = 0
        var createChannelQueries: [ChannelQuery] = []
        var updateChannelQueries: [ChannelQuery] = []
        var createTopicQueries: [ChannelQuery] = []
        var editTopicQueries: [ChannelQuery] = []
        var scopeSyncBodies: [E2eSyncRequestBody] = []
        var addMembersCalls = 0
        var enableCalls = 0
        var getGroupInfoCalls = 0
        var claimCalls = 0
        var completeCalls = 0
        var receiptCalls = 0
        var lastSubmittedGroupInfo: Data?

        var nextConsumeBatchHandler: ((ConsumeKeyPackagesBatchRequestBody, @escaping (Result<ConsumeKeyPackagesPayload, Error>) -> Void) -> Void)?
        var nextConsumeEnableHandler: ((@escaping (Result<ConsumeKeyPackagesPayload, Error>) -> Void) -> Void)?
        var nextCreateChannelHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var nextUpdateChannelHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var nextCreateTopicHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var nextEnableHandler: ((EnableEncryptionRequestBody, @escaping (Result<EmptyResponse, Error>) -> Void) -> Void)?
        var nextGetGroupInfoHandler: ((ChannelId, @escaping (Result<GroupInfoPayload, Error>) -> Void) -> Void)?
        var nextScopeSyncHandler: ((E2eSyncRequestBody, @escaping (Result<E2eSyncPayload, Error>) -> Void) -> Void)?
        var nextAddMembersHandler: ((@escaping (Result<EmptyResponse, Error>) -> Void) -> Void)?
        var nextGenerationHandler: ((@escaping (Result<MlsGenerationStatePayload, Error>) -> Void) -> Void)?
        var nextClaimHandler: ((@escaping (Result<MlsRebootstrapClaimPayload, Error>) -> Void) -> Void)?
        var nextCompleteHandler: ((@escaping (Result<MlsRebootstrapReceiptPayload, Error>) -> Void) -> Void)?
        var nextReceiptHandler: ((@escaping (Result<MlsRebootstrapReceiptPayload, Error>) -> Void) -> Void)?

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            switch endpoint.path {
            case .consumeKeyPackagesBatch:
                guard let body = endpoint.body as? ConsumeKeyPackagesBatchRequestBody else {
                    completion(.failure(ClientError.Unexpected("bad batch body")))
                    return
                }
                lock.lock()
                consumeBatchBodies.append(body)
                let handler = nextConsumeBatchHandler
                lock.unlock()
                if let handler {
                    handler(body) { res in
                        completion(res.map { $0 as! Response })
                    }
                } else {
                    let empty = try! JSONDecoder().decode(Response.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
                    completion(.success(empty))
                }
            case .consumeKeyPackages:
                lock.lock()
                consumeEnableCount += 1
                let handler = nextConsumeEnableHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    let empty = try! JSONDecoder().decode(Response.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
                    completion(.success(empty))
                }
            case .createChannel:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad createChannel body")))
                    return
                }
                lock.lock()
                createChannelQueries.append(q)
                if let gi = q.channelPayload?.groupInfo { lastSubmittedGroupInfo = Data(gi) }
                let handler = nextCreateChannelHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.failure(ClientError.Unexpected("no createChannel handler")))
                }
            case .updateChannel:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad updateChannel body")))
                    return
                }
                lock.lock()
                updateChannelQueries.append(q)
                let handler = nextUpdateChannelHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.failure(ClientError.Unexpected("no updateChannel handler")))
                }
            case .createTopic:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad createTopic body")))
                    return
                }
                lock.lock()
                createTopicQueries.append(q)
                if let gi = q.channelPayload?.groupInfo { lastSubmittedGroupInfo = Data(gi) }
                let handler = nextCreateTopicHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.failure(ClientError.Unexpected("no createTopic handler")))
                }
            case .editTopic:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad editTopic body")))
                    return
                }
                lock.lock()
                editTopicQueries.append(q)
                lock.unlock()
                completion(.failure(ClientError.Unexpected("unexpected editTopic route during topic creation")))
            case .e2eSync:
                guard let body = endpoint.body as? E2eSyncRequestBody else {
                    completion(.failure(ClientError.Unexpected("bad e2eSync body")))
                    return
                }
                lock.lock()
                scopeSyncBodies.append(body)
                let handler = nextScopeSyncHandler
                lock.unlock()
                if let handler {
                    handler(body) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let empty = try! JSONDecoder().decode(Response.self, from: Data(#"{"channels":{}}"#.utf8))
                    completion(.success(empty))
                }
            case .enableEncryption:
                guard let body = endpoint.body as? EnableEncryptionRequestBody else {
                    completion(.failure(ClientError.Unexpected("bad enable body")))
                    return
                }
                lock.lock()
                enableCalls += 1
                lastSubmittedGroupInfo = Data(body.groupInfo)
                let handler = nextEnableHandler
                lock.unlock()
                if let handler {
                    handler(body) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let ok = try! JSONDecoder().decode(Response.self, from: Data("{}".utf8))
                    completion(.success(ok))
                }
            case .getGroupInfo(let cid):
                lock.lock()
                getGroupInfoCalls += 1
                let handler = nextGetGroupInfoHandler
                let submitted = lastSubmittedGroupInfo
                lock.unlock()
                if let handler {
                    handler(cid) { res in completion(res.map { $0 as! Response }) }
                } else if let submitted {
                    let payload = Self.makeGroupInfoPayload(cid: cid, groupInfo: submitted, epoch: 1)
                    completion(.success(payload as! Response))
                } else {
                    completion(.failure(ClientError.Unexpected("no group_info")))
                }
            case .channelUpdate:
                lock.lock()
                addMembersCalls += 1
                let handler = nextAddMembersHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    let ok = try! JSONDecoder().decode(Response.self, from: Data("{}".utf8))
                    completion(.success(ok))
                }
            case .mlsGeneration:
                lock.lock()
                let handler = nextGenerationHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.failure(ClientError.Unexpected("no generation handler")))
                }
            case .claimMlsRebootstrap:
                lock.lock()
                claimCalls += 1
                let handler = nextClaimHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.failure(ClientError.Unexpected("no claim handler")))
                }
            case .completeMlsRebootstrap:
                lock.lock()
                completeCalls += 1
                let handler = nextCompleteHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.failure(ClientError.Unexpected("no complete handler")))
                }
            case .mlsRebootstrapReceipt:
                lock.lock()
                receiptCalls += 1
                let handler = nextReceiptHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.failure(ClientError.Unexpected("no receipt handler")))
                }
            default:
                if Response.self == EmptyResponse.self {
                    completion(.success(EmptyResponse() as! Response))
                } else {
                    completion(.failure(ClientError.Unexpected("unmocked endpoint \(endpoint.path)")))
                }
            }
        }

        static func makeChannelPayload(cid: ChannelId, mlsEnabled: Bool, includeMemberRoster: Bool = false) -> ChannelPayload {
            var channelObj: [String: Any] = [
                "id": cid.id,
                "type": cid.type.rawValue,
                "cid": cid.rawValue,
                "mls_enabled": mlsEnabled,
                "created_at": "2026-12-20T00:00:00Z",
                "updated_at": "2026-12-20T00:00:00Z"
            ]
            if includeMemberRoster {
                channelObj["member_count"] = 1
                channelObj["members"] = [
                    [
                        "user_id": "alice",
                        "channel_role": "owner",
                        "banned": false
                    ]
                ]
            }
            let obj: [String: Any] = [
                "channel": channelObj,
                "messages": [],
                "members": []
            ]
            let data = try! JSONSerialization.data(withJSONObject: obj)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try! decoder.decode(ChannelPayload.self, from: data)
        }

        static func makeGroupInfoPayload(
            cid: ChannelId,
            groupInfo: Data,
            epoch: Int,
            groupGeneration: Int = 0,
            groupId: Data? = nil
        ) -> GroupInfoPayload {
            var obj: [String: Any] = [
                "channel": [
                    "id": cid.id,
                    "type": cid.type.rawValue,
                    "cid": cid.rawValue,
                    "mls_enabled": true,
                    "created_at": "2026-12-20T00:00:00Z",
                    "updated_at": "2026-12-20T00:00:00Z"
                ],
                "group_info": groupInfo.base64EncodedString(),
                "epoch": epoch,
                "hash": "sha256-fixture",
                "is_stale": false,
                "group_generation": groupGeneration
            ]
            obj["group_id"] = groupId?.base64EncodedString() ?? NSNull()
            let data = try! JSONSerialization.data(withJSONObject: obj)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try! decoder.decode(GroupInfoPayload.self, from: data)
        }
    }

    private func makeProductionHarness(
        userId: String = "alice",
        root: URL? = nil,
        suiteName: String? = nil,
        seedChannelCid: ChannelId? = nil,
        seedMlsEnabled: Bool = false
    ) throws -> (root: URL, suite: String, defaults: UserDefaults, client: MlsClient, db: DatabaseContainer, api: B02MockAPIClient, repo: E2eRepository, updater: ChannelUpdater) {
        let dir = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("b02-ios-prod-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = suiteName ?? "b02.ios.prod.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: B02SecureStore())
        let client = MlsClient(storageFolderURL: dir, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: userId)

        let db = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !db.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        if let seedCid = seedChannelCid {
            try db.writableContext.performAndWait {
                let ctx = db.writableContext
                let dto = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: ctx) as! ChannelDTO
                let now = Date().bridgeDate
                dto.cid = seedCid.rawValue
                dto.typeRawValue = seedCid.type.rawValue
                dto.createdAt = now
                dto.updatedAt = now
                dto.mlsEnabled = seedMlsEnabled
                dto.mlsEpoch = seedMlsEnabled ? 1 : 0
                let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: ctx) as! UserDTO
                user.projectId = seedCid.projectId
                user.id = userId + seedCid.projectId
                user.setValue(false, forKey: "isOnline")
                user.setValue([String](), forKey: "teams")
                let member = NSEntityDescription.insertNewObject(forEntityName: "MemberDTO", into: ctx) as! MemberDTO
                member.setValue(dto.cid + userId, forKey: "id")
                member.user = user
                member.channelRoleRaw = MemberRole.owner.rawValue
                member.channel = dto
                dto.members.insert(member)
                dto.membership = member
                try ctx.save()
            }
            db.viewContext.performAndWait { db.viewContext.refreshAllObjects() }
        }

        let base = URL(string: "https://bellboy.test")!
        let enc = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let dec = DefaultRequestDecoder()
        let cfg = URLSessionConfiguration.ephemeral
        let api = B02MockAPIClient(
            sessionConfiguration: cfg,
            requestEncoder: enc,
            requestDecoder: dec,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: enc, decoder: dec, sessionConfiguration: cfg)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: cfg))
        )
        let repo = E2eRepository(
            database: db,
            eventNotificationCenter: EventNotificationCenter(database: db),
            mlsClient: client,
            apiClient: api
        )
        let updater = ChannelUpdater(
            channelRepository: ChannelRepository(database: db, apiClient: api),
            callRepository: CallRepository(apiClient: api),
            e2eRepository: repo,
            paginationStateHandler: MessagesPaginationStateHandler(),
            database: db,
            apiClient: api
        )
        return (dir, suite, defaults, client, db, api, repo, updater)
    }

    /// B02-IOS-01: DefaultRequestDecoder MUST decode HTTP 200 MLS generation, claim, receipt, and
    /// message-bearing payloads without classifying them as errors, while preserving 2xx explicit
    /// `ermis_code`, non-2xx structured 403/409 decoding, and 401 token refresh!
    func testDefaultRequestDecoderAllowsHttp200MlsPayloadsAndClassifiesErrors() throws {
        let decoder = DefaultRequestDecoder()
        let url = URL(string: "https://bellboy.test/v1/e2ee/mls")!
        func httpResp(_ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        }

        // 1. HTTP 200 MlsGenerationStatePayload (contains `state` & `reason`!)
        let genJson = Data(#"""
        {
          "group_generation": 0,
          "group_id": null,
          "current_epoch": 1,
          "membership_version": "mv-1",
          "state": "eligible",
          "reason": "repair_timeout_elapsed",
          "retryable": true,
          "capability": {
            "protocol_version": 1,
            "automatic_enabled": true,
            "repair_timeout_seconds": 900,
            "max_group_info_bytes": 65536,
            "max_ratchet_tree_bytes": 65536,
            "max_welcome_recipients": 64,
            "max_welcome_bytes": 131072
          }
        }
        """#.utf8)
        let genDecoded: MlsGenerationStatePayload = try decoder.decodeRequestResponse(data: genJson, response: httpResp(200), error: nil)
        XCTAssertEqual(genDecoded.state, .eligible)

        // 2. HTTP 200 MlsRebootstrapClaimPayload (contains `state` & `reason`!)
        let claimJson = Data(#"""
        {
          "operation_id": "op-1",
          "operation_key": "ok-1",
          "expected_generation": 0,
          "next_generation": 1,
          "expected_epoch": 1,
          "membership_version": "mv-1",
          "lease_token": "lease-1",
          "lease_expires_at": "2026-12-20T01:00:00Z",
          "incident_deadline_at": "2026-12-20T02:00:00Z",
          "state": "preparing",
          "reason": "repair_window_open",
          "retryable": true,
          "recipient_key_packages": []
        }
        """#.utf8)
        let claimDecoded: MlsRebootstrapClaimPayload = try decoder.decodeRequestResponse(data: claimJson, response: httpResp(200), error: nil)
        XCTAssertEqual(claimDecoded.state, .preparing)

        // 3. HTTP 200 MlsRebootstrapReceiptPayload (contains `state` & `reason`!)
        let receiptJson = Data(#"""
        {
          "operation_id": "op-1",
          "operation_key": "ok-1",
          "state": "activated",
          "reason": "repair_won_race",
          "retryable": false,
          "expected_generation": 0,
          "current_generation": 1,
          "current_epoch": 1,
          "group_id": "AQID",
          "membership_version": "mv-1",
          "delivery_pending": 0
        }
        """#.utf8)
        let receiptDecoded: MlsRebootstrapReceiptPayload = try decoder.decodeRequestResponse(data: receiptJson, response: httpResp(200), error: nil)
        XCTAssertEqual(receiptDecoded.state, .activated)

        // 4. HTTP 200 payload with a string `"message"` field decodes cleanly
        struct SimpleMessageResp: Decodable { let message: String }
        let msg200 = Data(#"{"message":"operation completed"}"#.utf8)
        let msgDecoded: SimpleMessageResp = try decoder.decodeRequestResponse(data: msg200, response: httpResp(200), error: nil)
        XCTAssertEqual(msgDecoded.message, "operation completed")

        // 5. Legacy HTTP 200 error envelope with EXPLICIT `ermis_code` still throws ClientError!
        let legacy200Err = Data(#"{"ermis_code":1001,"message":"legacy error"}"#.utf8)
        XCTAssertThrowsError(try decoder.decodeRequestResponse(data: legacy200Err, response: httpResp(200), error: nil) as SimpleMessageResp)

        // 6. HTTP 403 structured `mls_device_unauthorized` (without ermis_code) -> classified accurately
        let err403Data = Data(#"{"reason":"mls_device_unauthorized","message":"revoked"}"#.utf8)
        do {
            let _: SimpleMessageResp = try decoder.decodeRequestResponse(data: err403Data, response: httpResp(403), error: nil)
            XCTFail("Expected 403 error")
        } catch {
            XCTAssertTrue(KeyPackageIdempotency.isMlsDeviceUnauthorized(error))
        }

        // 7. HTTP 409 structured `key_package_idempotency_replay_unavailable` -> classified accurately
        let err400Concurrent = ErmisApiError(
            type: .unknown,
            statusCode: 400,
            message: "E2EE is already enabled on this channel (concurrent enable detected)"
        )
        XCTAssertTrue(KeyPackageIdempotency.isAlreadyEnabledError(err400Concurrent))
        XCTAssertFalse(KeyPackageIdempotency.isDefinitePreCommitRejection(err400Concurrent))

        let err409Data = Data(#"{"reason":"key_package_idempotency_replay_unavailable","message":"expired"}"#.utf8)
        do {
            let _: SimpleMessageResp = try decoder.decodeRequestResponse(data: err409Data, response: httpResp(409), error: nil)
            XCTFail("Expected 409 error")
        } catch {
            XCTAssertTrue(KeyPackageIdempotency.isReplayUnavailable409(error))
        }

        // 8. HTTP 401 -> ClientError.ExpiredToken for token refresh!
        let err401Data = Data(#"{"ermis_code":40,"message":"token expired"}"#.utf8)
        do {
            let _: SimpleMessageResp = try decoder.decodeRequestResponse(data: err401Data, response: httpResp(401), error: nil)
            XCTFail("Expected 401 ExpiredToken")
        } catch let expired as ClientError.ExpiredToken {
            XCTAssertNotNil(expired)
        }
    }

    /// B02-IOS-02 + B02-RS-21 parity: Repeating Team creation with 400 preserves established group,
    /// and a stale epoch-0 candidate cleanup cannot delete a distinct replacement candidate!
    func testEstablishedTeamCreateWith400PreservesGroupAndCandidateCleanupIsExact() throws {
        let proj = "11111111-1111-1111-1111-111111111111"
        let teamCid = try ChannelId(cid: "team:\(proj):est-team-ios02")
        let h = try makeProductionHarness(userId: "alice", seedChannelCid: teamCid, seedMlsEnabled: true)
        defer {
            try? FileManager.default.removeItem(at: h.root)
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        // Establish a real epoch-1 Team group with Bob!
        let bobProvider = Provider()
        let bobId = try Identity(provider: bobProvider, userId: "bob")
        let bobKp = try bobId.keyPackages(provider: bobProvider, count: 1).first!
        let prepared = try h.repo.prepareBootstrapMlsBundle(
            for: teamCid,
            memberKeypackages: [bobKp],
            expectedUserId: "alice",
            expectedDeviceId: h.client.currentDeviceId ?? "",
            verifyOwnership: { true }
        )
        try h.repo.mergePendingCommit(in: teamCid)
        let bobGroup = try Group.joinWithWelcomeWithPolicy(
            provider: bobProvider,
            welcome: try XCTUnwrap(prepared.commitBundle.welcome),
            ratchetTree: prepared.ratchetTree,
            allowExpiredTreeLeaves: false
        )
        let epochBefore = try h.client.loadGroup(with: teamCid.rawValue).epoch()
        XCTAssertEqual(epochBefore, 1)

        // Repeat createChannelWithId on the established Team where server returns 400!
        h.api.nextUpdateChannelHandler = { _, cb in
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 400, message: "bad request")))
        }
        let teamPayload = ChannelEditDetailPayload(
            cid: teamCid, name: "Team", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil
        )
        let teamQuery = ChannelQuery(channelPayload: teamPayload, projectId: proj, mlsEnabled: true)
        let exp = expectation(description: "reopen established team")
        h.updater.update(channelQuery: teamQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .success = res { XCTFail("Expected 400 failure") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        // Zero KP consume, zero createChannel, established epoch-1 group & decryptability intact!
        XCTAssertEqual(h.api.consumeBatchBodies.count, 0)
        XCTAssertEqual(h.api.createChannelQueries.count, 0)
        XCTAssertEqual(h.api.updateChannelQueries.count, 1)
        let survivingGroup = try h.client.loadGroup(with: teamCid.rawValue)
        XCTAssertEqual(survivingGroup.epoch(), 1)
        let (ctBytes, _) = try h.repo.encryptedMessage(
            E2ePayload(text: "still-alive", attachments: [], stickerUrl: nil),
            in: teamCid
        )
        let pt = try bobGroup.processMessage(provider: bobProvider, msg: Data(ctBytes))
        let ptString = String(data: try XCTUnwrap(pt.content), encoding: .utf8) ?? ""
        XCTAssertTrue(ptString.contains("still-alive"), "Bob must decrypt surviving epoch-1 message: \(ptString)")

        // Distinct epoch-0 candidates for SAME CID: Candidate 1 cleanup CANNOT delete Candidate 2!
        let raceCid = try ChannelId(cid: "team:\(proj):cand-race-ios02")
        let cand1 = try h.repo.prepareBootstrapMlsBundle(
            for: raceCid, memberKeypackages: [], expectedUserId: "alice",
            expectedDeviceId: h.client.currentDeviceId ?? "", verifyOwnership: { true }
        )
        XCTAssertTrue(
            h.repo.removeStagedCandidateIfMatches(
                cid: raceCid, expectedGroupId: cand1.groupId, expectedRatchetTree: cand1.ratchetTreeBytes,
                expectedUserId: "alice", expectedDeviceId: h.client.currentDeviceId ?? "", verifyOwnership: { true }
            )
        )
        let cand2 = try h.repo.prepareBootstrapMlsBundle(
            for: raceCid, memberKeypackages: [], expectedUserId: "alice",
            expectedDeviceId: h.client.currentDeviceId ?? "", verifyOwnership: { true }
        )
        XCTAssertEqual(cand1.groupId, cand2.groupId)
        XCTAssertNotEqual(cand1.ratchetTreeBytes, cand2.ratchetTreeBytes)
        XCTAssertFalse(
            h.repo.removeStagedCandidateIfMatches(
                cid: raceCid, expectedGroupId: cand1.groupId, expectedRatchetTree: cand1.ratchetTreeBytes,
                expectedUserId: "alice", expectedDeviceId: h.client.currentDeviceId ?? "", verifyOwnership: { true }
            )
        )
        XCTAssertTrue(h.client.isGroupLoaded(cid: raceCid.rawValue))

        // B02-RS-21 parity: valid signed gen-0 GroupInfo for UNRELATED CID stays `.pending`!
        let unrelatedCid = "messaging:\(proj):unrelated-ios21"
        let pOther = Provider()
        let idOther = try Identity(provider: pOther, userId: "carol")
        let gOther = try Group.createWithCid(provider: pOther, founder: idOther, cid: unrelatedCid)
        let bOther = try gOther.selfUpdate(provider: pOther, sender: idOther)
        XCTAssertEqual(
            MlsBootstrapOperationCoordinator.verifyAuthoritativeGroupInfo(
                serverGroupInfo: bOther.groupInfo,
                serverGroupId: nil,
                serverEpoch: 1,
                serverGroupGeneration: 0,
                isStale: false,
                expectedGroupInfo: cand2.groupInfo
            ),
            .pending
        )
    }

    /// B02-IOS-03: Established DM reopen sends CID-only query (no creation `data`), 0 KP consume,
    /// and rejects missing (404) or plaintext (`mls_enabled: false`) server responses!
    func testEstablishedDmReopenSendsCidOnlyQueryAndRejectsMissingOrPlaintext() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let h = try makeProductionHarness(userId: "alice")
        defer {
            try? FileManager.default.removeItem(at: h.root)
            h.defaults.removePersistentDomain(forName: h.suite)
        }
        let dmCid = h.repo.hashChannelId(projectId: proj, userIds: ["alice", "bob"])
        _ = try h.repo.prepareBootstrapMlsBundle(
            for: dmCid, memberKeypackages: [], expectedUserId: "alice",
            expectedDeviceId: h.client.currentDeviceId ?? "", verifyOwnership: { true }
        )
        try h.repo.mergePendingCommit(in: dmCid)

        let dmPayload = ChannelEditDetailPayload(type: .messaging, members: ["alice", "bob"])
        let dmQuery = ChannelQuery(channelPayload: dmPayload, projectId: proj, mlsEnabled: true)

        // 1. Valid encrypted server response -> CID-only query, NO `data` key, 0 KP consume!
        h.api.nextUpdateChannelHandler = { q, cb in
            XCTAssertEqual(q.cid, dmCid)
            XCTAssertNil(q.channelPayload, "Established DM reopen MUST omit creation channelPayload")
            let encoded = try! JSONSerialization.jsonObject(with: try! JSONEncoder().encode(q)) as! [String: Any]
            XCTAssertNil(encoded["data"], "Wire reopen JSON MUST NOT contain creation data")
            cb(.success(B02MockAPIClient.makeChannelPayload(cid: dmCid, mlsEnabled: true)))
        }
        let expOk = expectation(description: "dm reopen ok")
        h.updater.update(channelQuery: dmQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Expected encrypted reopen success, got \(err)") }
            expOk.fulfill()
        }
        wait(for: [expOk], timeout: 5)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 0)
        XCTAssertEqual(h.api.createChannelQueries.count, 0)

        // 2. Missing server channel (404) -> fails without creating Standard DM!
        h.api.nextUpdateChannelHandler = { _, cb in
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 404, message: "not found")))
        }
        let exp404 = expectation(description: "dm reopen 404")
        h.updater.update(channelQuery: dmQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .success = res { XCTFail("Missing server DM must NOT report success") }
            exp404.fulfill()
        }
        wait(for: [exp404], timeout: 5)
        XCTAssertEqual(h.api.createChannelQueries.count, 0)

        // 3. Existing Standard DM (`mls_enabled: false`) -> rejected as incompatible!
        h.api.nextUpdateChannelHandler = { _, cb in
            cb(.success(B02MockAPIClient.makeChannelPayload(cid: dmCid, mlsEnabled: false)))
        }
        let expPlain = expectation(description: "dm reopen plaintext rejected")
        h.updater.update(channelQuery: dmQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .success = res { XCTFail("Plaintext server DM must NOT report encrypted success") }
            expPlain.fulfill()
        }
        wait(for: [expPlain], timeout: 5)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 0)
    }

    /// B02-IOS-04:
    /// - Zero-KP gated topic fails explicitly against Bellboy's non-empty `welcome` requirement
    ///   without staging an orphaned candidate or calling `.createTopic`.
    /// - Real-KP gated topic sends `parent_cid` ONLY (omitting wire `cid`) + `gate: true` +
    ///   non-empty `welcome` on `.createTopic` and activates at epoch 1.
    /// - Non-gated inherited topic (`gate: false`) hits `.createTopic` (NEVER `.editTopic`!),
    ///   succeeds cleanly, performs 0 independent KP consumption, and creates no local MLS group.
    func testGatedTopicOmitsWireCidAndSendsGateTrueWhileInheritedSkipsConsume() throws {
        let proj = "33333333-3333-3333-3333-333333333333"
        let parentCid = try ChannelId(cid: "team:\(proj):parent-team")
        let zeroKpGatedCid = try ChannelId(cid: "topic:\(proj):gated-zero-kp")
        let gatedTopicCid = try ChannelId(cid: "topic:\(proj):gated-child")
        let inheritedTopicCid = try ChannelId(cid: "topic:\(proj):inherited-child")
        let h = try makeProductionHarness(userId: "alice")
        defer {
            try? FileManager.default.removeItem(at: h.root)
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        // Bellboy-equivalent validation (`channel_topic.rs:460-464,493-496`):
        // Gated E2EE topics MUST carry non-empty `welcome`, `ratchet_tree`, `group_info`, `epoch`.
        h.api.nextCreateTopicHandler = { q, cb in
            let encoded = try! JSONSerialization.jsonObject(with: try! JSONEncoder().encode(q)) as! [String: Any]
            let dataObj = encoded["data"] as? [String: Any]
            if dataObj?["gate"] as? Bool == true && dataObj?["mls_enabled"] as? Bool == true {
                let welcomeBytes = (dataObj?["welcome"] as? String).flatMap { Data(base64Encoded: $0) }
                let groupInfoBytes = (dataObj?["group_info"] as? String).flatMap { Data(base64Encoded: $0) }
                let ratchetTreeBytes = (dataObj?["ratchet_tree"] as? String).flatMap { Data(base64Encoded: $0) }
                guard let welcomeBytes, !welcomeBytes.isEmpty,
                      let groupInfoBytes, !groupInfoBytes.isEmpty,
                      let ratchetTreeBytes, !ratchetTreeBytes.isEmpty else {
                    cb(.failure(ErmisApiError(type: .unknown, statusCode: 400, message: "gated E2EE topic requires non-empty welcome")))
                    return
                }
            }
            cb(.success(B02MockAPIClient.makeChannelPayload(cid: q.cid!, mlsEnabled: true)))
        }

        // 1. Zero-KP gated topic -> fails cleanly WITHOUT calling `.createTopic` or staging an orphaned candidate!
        let zeroKpDetail = ChannelEditDetailPayload(
            cid: zeroKpGatedCid, name: "GatedZero", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil, gate: true
        )
        let zeroKpQuery = ChannelQuery(channelPayload: zeroKpDetail, projectId: proj, parentCid: parentCid, mlsEnabled: true)
        let expZero = expectation(description: "zero-kp gated topic rejected cleanly")
        h.updater.update(channelQuery: zeroKpQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .success = res { XCTFail("Zero-KP gated topic must fail explicitly per Bellboy contract") }
            expZero.fulfill()
        }
        wait(for: [expZero], timeout: 5)
        XCTAssertEqual(h.api.createTopicQueries.count, 0, "Zero-KP gated topic must NOT send invalid createTopic request")
        XCTAssertFalse(h.client.isGroupLoaded(cid: zeroKpGatedCid.rawValue), "Zero-KP gated topic must NOT leave orphaned candidate")
        if case .absent = h.repo.inspectLocalGroupStateForBootstrap(cid: zeroKpGatedCid) { } else {
            XCTFail("Zero-KP gated topic must leave local MLS state absent")
        }

        // 2. Real-KP gated topic -> consumes with parent_cid only, sends gate=true + non-empty welcome on .createTopic!
        let bobProvider = Provider()
        let bobId = try Identity(provider: bobProvider, userId: "bob")
        let bobKpBytes = try XCTUnwrap(try bobId.keyPackages(provider: bobProvider, count: 1).first).toBytes()
        h.api.nextConsumeBatchHandler = { _, cb in
            let jsonObj: [String: Any] = [
                "members": [["user_id": "bob", "key_packages": [["key_package": bobKpBytes.base64EncodedString(), "device_id": "bob-dev"]]]],
                "outcomes": [["user_id": "bob", "outcome": "ok"]]
            ]
            let data = try! JSONSerialization.data(withJSONObject: jsonObj)
            cb(.success(try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: data)))
        }
        let gatedDetail = ChannelEditDetailPayload(
            cid: gatedTopicCid, name: "Gated", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil, gate: true
        )
        let gatedQuery = ChannelQuery(channelPayload: gatedDetail, projectId: proj, parentCid: parentCid, mlsEnabled: true)
        let expGated = expectation(description: "gated topic created")
        h.updater.update(channelQuery: gatedQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Gated topic failed: \(err)") }
            expGated.fulfill()
        }
        wait(for: [expGated], timeout: 5)

        XCTAssertEqual(h.api.consumeBatchBodies.count, 2)
        let batchJson = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(h.api.consumeBatchBodies[1])) as? [String: Any]
        )
        XCTAssertEqual(batchJson["purpose"] as? String, "create_gated_topic")
        XCTAssertNil(batchJson["cid"], "Wire consume body MUST omit cid when parent_cid is set")
        XCTAssertEqual(batchJson["parent_cid"] as? String, parentCid.rawValue)
        XCTAssertEqual(h.api.createTopicQueries.count, 1)
        XCTAssertEqual(h.api.editTopicQueries.count, 0)
        XCTAssertEqual(try h.client.loadGroup(with: gatedTopicCid.rawValue).epoch(), 1)

        // 3. Inherited non-gated topic (`gate: false`) -> hits `.createTopic` (NEVER `.editTopic`!),
        // succeeds cleanly, performs ZERO independent KP consumption, and creates NO independent MLS group!
        let inheritedDetail = ChannelEditDetailPayload(
            cid: inheritedTopicCid, name: "Inherited", description: nil, imageURL: nil, isPublic: true,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil, gate: false
        )
        let inheritedQuery = ChannelQuery(channelPayload: inheritedDetail, projectId: proj, parentCid: parentCid, mlsEnabled: true)
        let expInh = expectation(description: "inherited topic created")
        h.updater.update(channelQuery: inheritedQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Inherited topic creation must succeed via .createTopic: \(err)") }
            expInh.fulfill()
        }
        wait(for: [expInh], timeout: 5)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 2, "Inherited topic MUST NOT consume KPs independently")
        XCTAssertEqual(h.api.createTopicQueries.count, 2, "Inherited topic creation MUST hit .createTopic endpoint")
        XCTAssertEqual(h.api.editTopicQueries.count, 0, "Inherited topic creation MUST NEVER hit .editTopic endpoint")
        XCTAssertFalse(h.client.isGroupLoaded(cid: inheritedTopicCid.rawValue))
    }

    /// B02-IOS-05: Completed addMembers retires its KP idempotency key so remove+re-add within 60s
    /// gets a distinct UUIDv7, while a lost ACK resumes the staged mutation with 0 extra consume!
    func testAddMembersRetiresIdempotencyKeyAcrossReAddAndResumesLostAckWithoutReConsume() throws {
        let proj = "44444444-4444-4444-4444-444444444444"
        let teamCid = try ChannelId(cid: "team:\(proj):add-members-ios05")
        let h = try makeProductionHarness(userId: "alice", seedChannelCid: teamCid, seedMlsEnabled: true)
        defer {
            try? FileManager.default.removeItem(at: h.root)
            h.defaults.removePersistentDomain(forName: h.suite)
        }
        _ = try h.repo.prepareBootstrapMlsBundle(
            for: teamCid, memberKeypackages: [], expectedUserId: "alice",
            expectedDeviceId: h.client.currentDeviceId ?? "", verifyOwnership: { true }
        )
        try h.repo.mergePendingCommit(in: teamCid)
        h.api.nextUpdateChannelHandler = { _, cb in
            cb(.success(B02MockAPIClient.makeChannelPayload(cid: teamCid, mlsEnabled: true, includeMemberRoster: true)))
        }

        // Part A: 0-KP membership-only add -> ACK -> immediate re-add within 60s MUST use distinct UUIDv7!
        let exp0a = expectation(description: "0-kp add 1")
        h.updater.addMembers(cid: teamCid, isMlsEnabled: true, userIds: ["bob"]) { err in
            XCTAssertNil(err)
            exp0a.fulfill()
        }
        wait(for: [exp0a], timeout: 5)
        let exp0b = expectation(description: "0-kp add 2")
        h.updater.addMembers(cid: teamCid, isMlsEnabled: true, userIds: ["bob"]) { err in
            XCTAssertNil(err)
            exp0b.fulfill()
        }
        wait(for: [exp0b], timeout: 5)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 2)
        XCTAssertNotEqual(
            h.api.consumeBatchBodies[0].idempotencyKey,
            h.api.consumeBatchBodies[1].idempotencyKey,
            "Completed 0-KP addMembers MUST retire its UUIDv7 before a subsequent add within 60s"
        )

        // Part B: Real-KP add -> lost ACK (timeout) -> resume with 0 extra KP consume -> ACK -> re-add gets distinct UUIDv7!
        let carolProvider = Provider()
        let carolId = try Identity(provider: carolProvider, userId: "carol")
        let carolKps = try carolId.keyPackages(provider: carolProvider, count: 2)
        var kpIdx = 0
        h.api.nextConsumeBatchHandler = { _, cb in
            let bytes = try! carolKps[min(kpIdx, carolKps.count - 1)].toBytes()
            kpIdx += 1
            let jsonObj: [String: Any] = [
                "members": [["user_id": "carol", "key_packages": [["key_package": bytes.base64EncodedString(), "device_id": "carol-dev"]]]],
                "outcomes": [["user_id": "carol", "outcome": "ok"]]
            ]
            let data = try! JSONSerialization.data(withJSONObject: jsonObj)
            cb(.success(try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: data)))
        }
        var shouldTimeoutAdd = true
        h.api.nextAddMembersHandler = { cb in
            if shouldTimeoutAdd {
                shouldTimeoutAdd = false
                cb(.failure(URLError(.timedOut)))
            } else {
                cb(.success(EmptyResponse()))
            }
        }
        let expLost = expectation(description: "lost ack add")
        h.updater.addMembers(cid: teamCid, isMlsEnabled: true, userIds: ["carol"]) { err in
            XCTAssertNotNil(err)
            expLost.fulfill()
        }
        wait(for: [expLost], timeout: 5)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 3)

        // Resume lost ACK -> ZERO extra KP consume!
        let expResume = expectation(description: "resume lost ack")
        h.updater.addMembers(cid: teamCid, isMlsEnabled: true, userIds: ["carol"]) { err in
            XCTAssertNil(err)
            expResume.fulfill()
        }
        wait(for: [expResume], timeout: 5)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 3, "Resuming lost-ACK membership mutation MUST NOT re-consume KPs")

        // Subsequent add of carol within 60s MUST acquire a brand-new UUIDv7 (retired on completion!)
        let expReAdd = expectation(description: "re-add after completion")
        h.updater.addMembers(cid: teamCid, isMlsEnabled: true, userIds: ["carol"]) { err in
            XCTAssertNil(err)
            expReAdd.fulfill()
        }
        wait(for: [expReAdd], timeout: 5)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 4)
        XCTAssertNotEqual(
            h.api.consumeBatchBodies[2].idempotencyKey,
            h.api.consumeBatchBodies[3].idempotencyKey,
            "Completed MLS addMembers MUST retire its UUIDv7 so re-add within 60s uses a fresh UUIDv7"
        )
    }

    /// B02-IOS-06: Staged bootstrap survives runtime reset AND repository/provider recreation,
    /// reconciling with 0 extra KP consumption; merge failure retains `acceptedAwaitingLocalInstall`!
    func testPersistentBootstrapSurvivesRepoRestartAndMergeFailureRetainsInstall() throws {
        let proj = "55555555-5555-5555-5555-555555555555"
        let teamCid = try ChannelId(cid: "team:\(proj):persist-ios06")
        let sharedDir = FileManager.default.temporaryDirectory.appendingPathComponent("b02-ios06-\(UUID().uuidString)")
        let sharedSuite = "b02.ios06.\(UUID().uuidString)"
        let h1 = try makeProductionHarness(userId: "alice", root: sharedDir, suiteName: sharedSuite, seedChannelCid: teamCid, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: sharedDir)
            h1.defaults.removePersistentDomain(forName: sharedSuite)
        }

        // 1. Enable hits ambiguous 500 after staging native epoch-0 pending commit!
        h1.api.nextEnableHandler = { _, cb in
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 500, message: "post-commit 500")))
        }
        let exp500 = expectation(description: "ambiguous enable 500")
        h1.updater.enableEncryption(in: teamCid) { err in
            XCTAssertNotNil(err)
            exp500.fulfill()
        }
        wait(for: [exp500], timeout: 5)
        let submittedGi = try XCTUnwrap(h1.api.lastSubmittedGroupInfo)
        XCTAssertEqual(h1.api.consumeEnableCount, 1)

        // 2. Release runtime & recreate brand-new MlsClient + E2eRepository + ChannelUpdater against SAME persistent dir & UserDefaults!
        h1.repo.reset()
        let h2 = try makeProductionHarness(userId: "alice", root: sharedDir, suiteName: sharedSuite, seedChannelCid: teamCid, seedMlsEnabled: false)
        h2.api.lastSubmittedGroupInfo = submittedGi
        h2.api.nextEnableHandler = { _, cb in
            // Server says already_enabled -> reconcile via GET /group_info!
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 409, message: "already_enabled", reason: "already_enabled")))
        }
        let expRecover = expectation(description: "reconcile after repo recreation")
        h2.updater.enableEncryption(in: teamCid) { err in
            XCTAssertNil(err)
            expRecover.fulfill()
        }
        wait(for: [expRecover], timeout: 5)
        XCTAssertEqual(h2.api.consumeEnableCount, 0, "Restored staged bootstrap MUST reconcile with 0 extra KP consumption")
        XCTAssertEqual(try h2.client.loadGroup(with: teamCid.rawValue).epoch(), 1)

        // 3. Merge-failure durability check: markAcceptedAwaitingLocalInstall persists across coordinator recreation!
        let scope = MlsBootstrapOperationCoordinator.ScopeKey(
            userId: "alice", deviceId: "dev-1", projectId: proj, targetKey: "enable:\(teamCid.rawValue)"
        )
        let coordA = MlsBootstrapOperationCoordinator(defaults: h2.defaults)
        let tok = try XCTUnwrap(coordA.tryBegin(scope: scope, cid: teamCid.rawValue))
        XCTAssertTrue(
            coordA.recordStagedTransmission(
                token: tok, cid: teamCid.rawValue, kpScopeKey: "kps", idempotencyKey: "k1",
                payload: EnableEncryptionRequestBody(commit: Data([1]), welcome: Data(), ratchetTree: Data([2]), epoch: 0, groupInfo: Data([3])),
                expectedGroupInfo: Data([3]), expectedGroupId: Data(teamCid.rawValue.utf8), expectedRatchetTree: Data([2])
            )
        )
        XCTAssertNotNil(coordA.markAcceptedAwaitingLocalInstall(tok, acceptedEpoch: 1))
        let coordB = MlsBootstrapOperationCoordinator(defaults: h2.defaults)
        XCTAssertEqual(coordB.getStaged(scope: scope)?.acceptedAwaitingLocalInstall, true)
        XCTAssertEqual(coordB.getStaged(scope: scope)?.acceptedEpoch, 1)
    }

    /// B02-IOS-07: Deallocating ChannelUpdater mid-consume, mid-enable, or mid-GroupInfo MUST NOT
    /// strand the repository's single-flight token!
    func testDeallocatingChannelUpdaterMidEnableNeverStrandsToken() throws {
        let proj = "66666666-6666-6666-6666-666666666666"
        let teamCid = try ChannelId(cid: "team:\(proj):dealloc-ios07")
        let h = try makeProductionHarness(userId: "alice", seedChannelCid: teamCid, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: h.root)
            h.defaults.removePersistentDomain(forName: h.suite)
        }

        // Case 1: Delay consume callback, deallocate originating ChannelUpdater, then deliver failure -> replacement succeeds!
        var delayedConsumeCb: ((Result<ConsumeKeyPackagesPayload, Error>) -> Void)?
        h.api.nextConsumeEnableHandler = { cb in delayedConsumeCb = cb }
        weak var weakUpdater1: ChannelUpdater?
        autoreleasepool {
            let tempUpdater = ChannelUpdater(
                channelRepository: ChannelRepository(database: h.db, apiClient: h.api),
                callRepository: CallRepository(apiClient: h.api),
                e2eRepository: h.repo,
                paginationStateHandler: MessagesPaginationStateHandler(),
                database: h.db,
                apiClient: h.api
            )
            weakUpdater1 = tempUpdater
            tempUpdater.enableEncryption(in: teamCid) { _ in }
        }
        XCTAssertNil(weakUpdater1, "Originating ChannelUpdater must be deallocated before callback fires")
        delayedConsumeCb?(.failure(URLError(.timedOut)))

        // Case 2: Delay enable callback, deallocate originating ChannelUpdater, then deliver 500 -> replacement reconciles with 0 extra KP consume!
        h.api.nextConsumeEnableHandler = nil
        var delayedEnableCb: ((Result<EmptyResponse, Error>) -> Void)?
        h.api.nextEnableHandler = { _, cb in delayedEnableCb = cb }
        weak var weakUpdater2: ChannelUpdater?
        autoreleasepool {
            let tempUpdater = ChannelUpdater(
                channelRepository: ChannelRepository(database: h.db, apiClient: h.api),
                callRepository: CallRepository(apiClient: h.api),
                e2eRepository: h.repo,
                paginationStateHandler: MessagesPaginationStateHandler(),
                database: h.db,
                apiClient: h.api
            )
            weakUpdater2 = tempUpdater
            tempUpdater.enableEncryption(in: teamCid) { _ in }
        }
        XCTAssertNil(weakUpdater2)
        delayedEnableCb?(.failure(ErmisApiError(type: .unknown, statusCode: 500, message: "ambiguous 500")))

        // Case 3: Replacement updater resumes staged enable; delay GroupInfo, deallocate updater, deliver failure -> third updater completes cleanly!
        h.api.nextEnableHandler = { _, cb in cb(.success(EmptyResponse())) }
        var delayedGiCb: ((Result<GroupInfoPayload, Error>) -> Void)?
        h.api.nextGetGroupInfoHandler = { _, cb in delayedGiCb = cb }
        weak var weakUpdater3: ChannelUpdater?
        autoreleasepool {
            let tempUpdater = ChannelUpdater(
                channelRepository: ChannelRepository(database: h.db, apiClient: h.api),
                callRepository: CallRepository(apiClient: h.api),
                e2eRepository: h.repo,
                paginationStateHandler: MessagesPaginationStateHandler(),
                database: h.db,
                apiClient: h.api
            )
            weakUpdater3 = tempUpdater
            tempUpdater.enableEncryption(in: teamCid) { _ in }
        }
        XCTAssertNil(weakUpdater3)
        delayedGiCb?(.failure(URLError(.timedOut)))

        // Final replacement updater MUST NOT see "already in flight" and settles cleanly with 0 extra consume!
        let consumeBeforeFinal = h.api.consumeEnableCount
        h.api.nextGetGroupInfoHandler = nil
        let expDone = expectation(description: "replacement updater succeeds")
        h.updater.enableEncryption(in: teamCid) { err in
            XCTAssertNil(err, "Replacement updater must not fail with stranded single-flight token")
            expDone.fulfill()
        }
        wait(for: [expDone], timeout: 5)
        XCTAssertEqual(h.api.consumeEnableCount, consumeBeforeFinal)
        XCTAssertEqual(try h.client.loadGroup(with: teamCid.rawValue).epoch(), 1)
    }

    /// B02-IOS-08: Delayed 403 `mls_device_unauthorized` callbacks on claim, complete, and receipt
    /// after an account/device switch MUST fence ONLY the originating principal and NEVER fence
    /// or mutate readiness of the replacement account/device!
    func testDelayedRebootstrap403FencesOriginatingPrincipalNotReplacementSession() throws {
        let proj = "77777777-7777-7777-7777-777777777777"
        let cid = try ChannelId(cid: "team:\(proj):rebootstrap-ios08")
        let err403 = ClientError(
            with: ErmisApiError(type: .noPermission, statusCode: 403, message: "revoked", reason: "mls_device_unauthorized")
        )
        let eligibleGenData = Data(#"""
        {
          "group_generation": 0,
          "group_id": null,
          "current_epoch": 1,
          "membership_version": "mv-1",
          "state": "eligible",
          "reason": "repair_timeout_elapsed",
          "retryable": true,
          "capability": {
            "protocol_version": 1,
            "automatic_enabled": true,
            "repair_timeout_seconds": 900,
            "max_group_info_bytes": 65536,
            "max_ratchet_tree_bytes": 65536,
            "max_welcome_recipients": 64,
            "max_welcome_bytes": 131072
          }
        }
        """#.utf8)
        let eligibleGen = try JSONDecoder.default.decode(MlsGenerationStatePayload.self, from: eligibleGenData)

        let claimData = Data(#"""
        {
          "operation_id": "11111111-1111-4111-8111-111111111111",
          "operation_key": "ok-ios08",
          "expected_generation": 0,
          "next_generation": 1,
          "expected_epoch": 1,
          "membership_version": "mv-1",
          "lease_token": "lease-1",
          "lease_expires_at": "2026-12-20T01:00:00Z",
          "incident_deadline_at": "2026-12-20T02:00:00Z",
          "state": "preparing",
          "reason": "repair_window_open",
          "retryable": true,
          "recipient_key_packages": []
        }
        """#.utf8)

        // Test delayed 403 across all 3 stages: claim, complete, and receipt!
        for stage in ["claim", "complete", "receipt"] {
            let h = try makeProductionHarness(userId: "alice")
            defer {
                try? FileManager.default.removeItem(at: h.root)
                h.defaults.removePersistentDomain(forName: h.suite)
            }
            let aliceDeviceId = try XCTUnwrap(h.client.currentDeviceId)
            var delayedClaimCb: ((Result<MlsRebootstrapClaimPayload, Error>) -> Void)?
            var delayedCompleteCb: ((Result<MlsRebootstrapReceiptPayload, Error>) -> Void)?
            var delayedReceiptCb: ((Result<MlsRebootstrapReceiptPayload, Error>) -> Void)?

            h.api.nextGenerationHandler = { cb in cb(.success(eligibleGen)) }
            if stage == "claim" {
                h.api.nextClaimHandler = { cb in delayedClaimCb = cb }
            } else if stage == "complete" {
                h.api.nextClaimHandler = { cb in
                    let raw = try! JSONDecoder.default.decode(MlsRebootstrapClaimPayload.self, from: claimData)
                    // Make operationKey match intent saved in UserDefaults
                    cb(.success(raw))
                }
                h.api.nextCompleteHandler = { cb in delayedCompleteCb = cb }
            } else {
                // Pre-seed checkpoint so generation discovery enters reconcileMlsRebootstrapCheckpoint -> receipt!
                let body = CompleteMlsRebootstrapRequestBody(
                    operationId: "22222222-2222-4222-8222-222222222222",
                    operationKey: "ok-receipt",
                    leaseToken: "lease-r",
                    expectedGeneration: 0,
                    expectedEpoch: 1,
                    newGeneration: 1,
                    newEpoch: 1,
                    membershipVersion: "mv-1",
                    groupId: [1, 2, 3],
                    groupInfo: [4, 5, 6],
                    ratchetTree: [7, 8, 9],
                    welcome: nil,
                    recipients: []
                )
                let cp = E2eeMlsRebootstrapCheckpoint(cid: cid.rawValue, providerPath: "/tmp/unused", completeBody: body)
                let accDigest = SHA256.hash(data: Data("alice".utf8)).map { String(format: "%02x", $0) }.joined()
                let cidDigest = SHA256.hash(data: Data(cid.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
                h.defaults.set(try JSONEncoder().encode(cp), forKey: "ermis_mls_rebootstrap_checkpoint_v1:\(accDigest):\(cidDigest)")
                h.api.nextReceiptHandler = { cb in delayedReceiptCb = cb }
            }

            if stage == "complete" {
                // Pre-seed matching claim intent so claim.operationKey == operationKey succeeds and reaches complete!
                let accDigest = SHA256.hash(data: Data("alice".utf8)).map { String(format: "%02x", $0) }.joined()
                let cidDigest = SHA256.hash(data: Data(cid.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
                let intentKey = "ermis_mls_rebootstrap_claim_intent_v1:ermis_mls_rebootstrap_checkpoint_v1:\(accDigest):\(cidDigest)"
                let intent = E2eeMlsRebootstrapClaimIntent(
                    cid: cid.rawValue, operationKey: "ok-ios08",
                    expectedGeneration: 0, expectedEpoch: 1, protocolVersion: 1
                )
                h.defaults.set(try JSONEncoder().encode(intent), forKey: intentKey)
            }

            h.repo.ensureE2eeReady(for: cid) { _ in }
            // Wait briefly for async bootstrap dispatch to reach the delayed stage
            let waitExp = expectation(description: "reached \(stage)")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { waitExp.fulfill() }
            wait(for: [waitExp], timeout: 2)

            // Now switch account/device to replacement principal `bob` BEFORE the delayed 403 arrives!
            h.repo.reset()
            try h.client.setup(with: "bob")
            let bobDeviceId = try XCTUnwrap(h.client.currentDeviceId)
            XCTAssertNotEqual(aliceDeviceId, bobDeviceId)
            let completeBefore = h.api.completeCalls
            let receiptBefore = h.api.receiptCalls

            switch stage {
            case "claim":
                XCTAssertNotNil(delayedClaimCb, "claim callback should have been captured")
                delayedClaimCb?(.failure(err403))
            case "complete":
                XCTAssertNotNil(delayedCompleteCb, "complete callback should have been captured")
                delayedCompleteCb?(.failure(err403))
            default:
                XCTAssertNotNil(delayedReceiptCb, "receipt callback should have been captured")
                delayedReceiptCb?(.failure(err403))
            }

            // Replacement principal `bob` MUST remain unfenced & untouched!
            XCTAssertFalse(h.repo.isTerminalDeviceUnauthorized(cid: cid.rawValue), "\(stage): replacement principal Bob MUST NOT be fenced")
            XCTAssertNotEqual(h.repo.readiness(for: cid), .manualInterventionRequired, "\(stage): Bob's readiness MUST NOT be mutated by Alice's stale 403")
            XCTAssertEqual(h.api.completeCalls, completeBefore, "\(stage): stale callback must dispatch 0 retries")
            XCTAssertEqual(h.api.receiptCalls, receiptBefore, "\(stage): stale callback must dispatch 0 retries")

            // Originating principal `alice` MUST hold its durable terminal fence!
            let storeCheck = E2eeMlsTerminalDeviceUnauthorizedStore(defaults: h.defaults)
            XCTAssertTrue(
                storeCheck.isFenced(userId: "alice", deviceId: aliceDeviceId, cid: cid.rawValue),
                "\(stage): originating principal Alice MUST be durably fenced"
            )
            XCTAssertFalse(
                storeCheck.isFenced(userId: "bob", deviceId: bobDeviceId, cid: cid.rawValue),
                "\(stage): replacement principal Bob MUST NOT have durable fence"
            )
        }
    }

    /// B02-IOS-06:
    /// - Interrupt BOTH create and enable immediately after native SQLite save and BEFORE
    ///   staged-record persistence; recreate provider & repository -> 0 extra KP consumption and
    ///   deterministic recovery to epoch 1!
    /// - Orphaned epoch-0 candidate without evidence & corrupt persistence fail closed BEFORE KP consume!
    /// - Observable persistence write failure prevents HTTP transmission while retaining candidate.
    /// - Real merge/save fault injection retains `acceptedAwaitingLocalInstall` and succeeds on retry with 0 HTTP!
    func testInterruptedPreparationBeforeStagedPersistAndRealMergeSaveFailureRecoverDeterministically() throws {
        let proj = "88888888-8888-8888-8888-888888888888"

        // --- Part A: Create interrupted right after native save, before staged-record persistence ---
        let createCid = try ChannelId(cid: "team:\(proj):interrupt-create-ios06")
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("b02-ios06-a-\(UUID().uuidString)")
        let suiteA = "b02.ios06.a.\(UUID().uuidString)"
        let hA1 = try makeProductionHarness(userId: "alice", root: dirA, suiteName: suiteA)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            hA1.defaults.removePersistentDomain(forName: suiteA)
        }
        let bobProviderA = Provider()
        let bobIdA = try Identity(provider: bobProviderA, userId: "bob")
        let bobKpA = try XCTUnwrap(try bobIdA.keyPackages(provider: bobProviderA, count: 1).first).toBytes()
        hA1.api.nextConsumeBatchHandler = { _, cb in
            let obj: [String: Any] = [
                "members": [["user_id": "bob", "key_packages": [["key_package": bobKpA.base64EncodedString(), "device_id": "bob-a"]]]],
                "outcomes": [["user_id": "bob", "outcome": "ok"]]
            ]
            cb(.success(try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: try! JSONSerialization.data(withJSONObject: obj))))
        }
        hA1.repo.onAfterBootstrapPrepareBeforeStagedPersist = { _ in
            throw ClientError.Unexpected("simulated_crash_after_native_save_before_staged_record")
        }
        let createDetail = ChannelEditDetailPayload(
            cid: createCid, name: "InterruptCreate", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil, gate: nil
        )
        let createQuery = ChannelQuery(channelPayload: createDetail, projectId: proj, mlsEnabled: true)
        let expIntA = expectation(description: "create interrupted after native save")
        hA1.updater.update(channelQuery: createQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .success = res { XCTFail("Interrupted create must fail") }
            expIntA.fulfill()
        }
        wait(for: [expIntA], timeout: 5)
        XCTAssertEqual(hA1.api.consumeBatchBodies.count, 1)
        XCTAssertEqual(hA1.api.createChannelQueries.count, 0, "Interrupted create must NOT transmit HTTP")
        XCTAssertEqual(try hA1.client.loadGroup(with: createCid.rawValue).epoch(), 0, "Native epoch-0 candidate persisted before interruption")

        // Recreate brand-new provider + repository + updater -> MUST recover with ZERO extra KP consumption!
        hA1.repo.reset()
        let hA2 = try makeProductionHarness(userId: "alice", root: dirA, suiteName: suiteA)
        hA2.api.nextCreateChannelHandler = { q, cb in
            cb(.success(B02MockAPIClient.makeChannelPayload(cid: q.cid!, mlsEnabled: true)))
        }
        let expRecA = expectation(description: "create recovered deterministically")
        hA2.updater.update(channelQuery: createQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Interrupted create recovery failed: \(err)") }
            expRecA.fulfill()
        }
        wait(for: [expRecA], timeout: 5)
        XCTAssertEqual(hA2.api.consumeBatchBodies.count, 0, "Create recovery MUST consume 0 additional KPs")
        XCTAssertEqual(hA2.api.createChannelQueries.count, 1)
        XCTAssertEqual(try hA2.client.loadGroup(with: createCid.rawValue).epoch(), 1)

        // --- Part B: Enable interrupted right after native save, before staged-record persistence ---
        // Plus observable persistence write failure & real merge/save fault injection!
        let enableCid = try ChannelId(cid: "team:\(proj):interrupt-enable-ios06")
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("b02-ios06-b-\(UUID().uuidString)")
        let suiteB = "b02.ios06.b.\(UUID().uuidString)"
        let hB1 = try makeProductionHarness(userId: "alice", root: dirB, suiteName: suiteB, seedChannelCid: enableCid, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: dirB)
            hB1.defaults.removePersistentDomain(forName: suiteB)
        }
        hB1.repo.onAfterBootstrapPrepareBeforeStagedPersist = { _ in
            throw ClientError.Unexpected("simulated_crash_after_enable_native_save")
        }
        let expIntB = expectation(description: "enable interrupted after native save")
        hB1.updater.enableEncryption(in: enableCid) { err in
            XCTAssertNotNil(err)
            expIntB.fulfill()
        }
        wait(for: [expIntB], timeout: 5)
        XCTAssertEqual(hB1.api.consumeEnableCount, 1)
        XCTAssertEqual(hB1.api.enableCalls, 0)
        XCTAssertEqual(try hB1.client.loadGroup(with: enableCid.rawValue).epoch(), 0)

        // Recreate hB2: first inject observable persistence write failure on staged record -> 0 HTTP, 0 extra KP!
        hB1.repo.reset()
        let hB2 = try makeProductionHarness(userId: "alice", root: dirB, suiteName: suiteB, seedChannelCid: enableCid, seedMlsEnabled: false)
        hB2.repo.mlsBootstrapCoordinator.persistWriteHook = { key, _ in
            if key == "ermis_mls_staged_bootstraps_v1" {
                throw ClientError.Unexpected("injected_persist_write_failure")
            }
        }
        let expPersistFail = expectation(description: "observable persist failure")
        hB2.updater.enableEncryption(in: enableCid) { err in
            XCTAssertNotNil(err, "Persistence write failure must be observable")
            expPersistFail.fulfill()
        }
        wait(for: [expPersistFail], timeout: 5)
        XCTAssertEqual(hB2.api.consumeEnableCount, 0)
        XCTAssertEqual(hB2.api.enableCalls, 0, "Must NOT transmit HTTP when staged persistence fails")

        // Clear persist hook, inject REAL merge/save fault once -> retains acceptedAwaitingLocalInstall at epoch 0!
        hB2.repo.mlsBootstrapCoordinator.persistWriteHook = nil
        var shouldFailMerge = true
        hB2.repo.onBeforeBootstrapMergeSave = { _ in
            if shouldFailMerge {
                shouldFailMerge = false
                throw ClientError.Unexpected("injected_real_merge_save_failure")
            }
        }
        let expMergeFail = expectation(description: "real merge/save failure")
        hB2.updater.enableEncryption(in: enableCid) { err in
            XCTAssertNotNil(err, "Real merge/save failure must surface error")
            expMergeFail.fulfill()
        }
        wait(for: [expMergeFail], timeout: 5)
        XCTAssertEqual(hB2.api.consumeEnableCount, 0, "Recovered enable MUST consume 0 additional KPs")
        XCTAssertEqual(hB2.api.enableCalls, 1)
        XCTAssertEqual(try hB2.client.loadGroup(with: enableCid.rawValue).epoch(), 0, "Failed merge/save leaves group unmerged")

        // Retry after merge/save fault clears -> installs locally to epoch 1 with 0 HTTP and 0 KP consume!
        let enableCallsBeforeRetry = hB2.api.enableCalls
        let giCallsBeforeRetry = hB2.api.getGroupInfoCalls
        let expMergeRetry = expectation(description: "retry installs locally after merge fault")
        hB2.updater.enableEncryption(in: enableCid) { err in
            XCTAssertNil(err, "Subsequent local install retry must succeed: \(String(describing: err))")
            expMergeRetry.fulfill()
        }
        wait(for: [expMergeRetry], timeout: 5)
        XCTAssertEqual(hB2.api.consumeEnableCount, 0)
        XCTAssertEqual(hB2.api.enableCalls, enableCallsBeforeRetry, "acceptedAwaitingLocalInstall retry must send 0 enable HTTP")
        XCTAssertEqual(hB2.api.getGroupInfoCalls, giCallsBeforeRetry, "acceptedAwaitingLocalInstall retry must send 0 GroupInfo HTTP")
        XCTAssertEqual(try hB2.client.loadGroup(with: enableCid.rawValue).epoch(), 1)

        // --- Part C: Orphaned epoch-0 candidate without evidence & corrupt persistence fail closed BEFORE KP consume ---
        let orphanCid = try ChannelId(cid: "team:\(proj):orphan-epoch0-ios06")
        let hC = try makeProductionHarness(userId: "alice", seedChannelCid: orphanCid, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: hC.root)
            hC.defaults.removePersistentDomain(forName: hC.suite)
        }
        _ = try hC.repo.prepareBootstrapMlsBundle(
            for: orphanCid, memberKeypackages: [], expectedUserId: "alice",
            expectedDeviceId: hC.client.currentDeviceId ?? "", verifyOwnership: { true }
        )
        let expOrphanCreate = expectation(description: "orphan create fails closed")
        let orphanDetail = ChannelEditDetailPayload(
            cid: orphanCid, name: "Orphan", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice"], invites: [], coolDownDuration: nil, filterWords: nil, gate: nil
        )
        hC.updater.update(channelQuery: ChannelQuery(channelPayload: orphanDetail, projectId: proj, mlsEnabled: true), isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .success = res { XCTFail("Orphaned epoch-0 create must fail closed") }
            expOrphanCreate.fulfill()
        }
        wait(for: [expOrphanCreate], timeout: 5)
        XCTAssertEqual(hC.api.consumeBatchBodies.count, 0, "Orphaned epoch-0 create MUST NOT consume KPs")

        let expOrphanEnable = expectation(description: "orphan enable fails closed")
        hC.updater.enableEncryption(in: orphanCid) { err in
            XCTAssertNotNil(err, "Orphaned epoch-0 enable must fail closed")
            expOrphanEnable.fulfill()
        }
        wait(for: [expOrphanEnable], timeout: 5)
        XCTAssertEqual(hC.api.consumeEnableCount, 0, "Orphaned epoch-0 enable MUST NOT consume KPs")
        XCTAssertEqual(try hC.client.loadGroup(with: orphanCid.rawValue).epoch(), 0, "Orphaned candidate preserved intact")

        // Corrupt persisted UserDefaults bytes -> fails closed BEFORE KP consume!
        let corruptSuite = "b02.ios06.corrupt.\(UUID().uuidString)"
        let corruptDir = FileManager.default.temporaryDirectory.appendingPathComponent("b02-ios06-corrupt-\(UUID().uuidString)")
        let corruptDefaults = try XCTUnwrap(UserDefaults(suiteName: corruptSuite))
        corruptDefaults.set(Data("not-valid-json".utf8), forKey: "ermis_mls_staged_bootstraps_v1")
        let hCorrupt = try makeProductionHarness(userId: "alice", root: corruptDir, suiteName: corruptSuite, seedChannelCid: orphanCid, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: corruptDir)
            corruptDefaults.removePersistentDomain(forName: corruptSuite)
        }
        XCTAssertTrue(hCorrupt.repo.mlsBootstrapCoordinator.isPersistenceUnhealthy)
        let expCorrupt = expectation(description: "corrupt persistence fails closed")
        hCorrupt.updater.enableEncryption(in: orphanCid) { err in
            XCTAssertNotNil(err)
            expCorrupt.fulfill()
        }
        wait(for: [expCorrupt], timeout: 5)
        XCTAssertEqual(hCorrupt.api.consumeEnableCount, 0, "Corrupt bootstrap store MUST fail closed before KP consume")
    }

    /// B02-IOS-09: Serialized exact-candidate installation rejects replacement same-CID candidate B
    /// (both epoch-0 pending AND operational epoch-1), newer generation markers, and pending
    /// membership mutations while keeping candidate A's evidence intact!
    func testAcceptedBootstrapInstallRejectsReplacementCandidateNewerGenerationAndPendingMembershipCommit() throws {
        let proj = "99999999-9999-9999-9999-999999999999"
        let cid = try ChannelId(cid: "team:\(proj):candidate-ownership-ios09")
        let h = try makeProductionHarness(userId: "alice", seedChannelCid: cid, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: h.root)
            h.defaults.removePersistentDomain(forName: h.suite)
        }
        let devId = try XCTUnwrap(h.client.currentDeviceId)

        // 1. Stage candidate A through real `enableEncryption`, holding its GET /group_info callback!
        var delayedGiCb: ((Result<GroupInfoPayload, Error>) -> Void)?
        var candidateAGroupInfo: Data?
        h.api.nextEnableHandler = { body, cb in
            candidateAGroupInfo = Data(body.groupInfo)
            cb(.success(EmptyResponse()))
        }
        h.api.nextGetGroupInfoHandler = { _, cb in delayedGiCb = cb }

        let expA = expectation(description: "candidate A install blocked by replacement B")
        var candidateAError: Error?
        h.updater.enableEncryption(in: cid) { err in
            candidateAError = err
            expA.fulfill()
        }
        let waitHold = expectation(description: "GI held")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { waitHold.fulfill() }
        wait(for: [waitHold], timeout: 2)
        let giA = try XCTUnwrap(candidateAGroupInfo)

        // Replace native group with same-CID candidate B (epoch 0 with pending commit, DIFFERENT Leaf 0 key!)
        let stagedA = try XCTUnwrap(
            h.repo.mlsBootstrapCoordinator.getStaged(
                scope: MlsBootstrapOperationCoordinator.ScopeKey(
                    userId: "alice", deviceId: devId, projectId: proj, targetKey: "enable:\(cid.rawValue)"
                )
            )
        )
        XCTAssertTrue(
            h.repo.removeStagedCandidateIfMatches(
                cid: cid,
                expectedGroupId: stagedA.expectedGroupId,
                expectedRatchetTree: stagedA.expectedRatchetTree,
                expectedUserId: "alice",
                expectedDeviceId: devId,
                verifyOwnership: { true }
            )
        )
        let candB = try h.repo.prepareBootstrapMlsBundle(
            for: cid, memberKeypackages: [], expectedUserId: "alice",
            expectedDeviceId: devId, verifyOwnership: { true }
        )

        // Now deliver candidate A's matching GroupInfo!
        delayedGiCb?(.success(B02MockAPIClient.makeGroupInfoPayload(cid: cid, groupInfo: giA, epoch: 1)))
        wait(for: [expA], timeout: 5)
        XCTAssertNotNil(candidateAError, "Installing A MUST fail when same-CID candidate B replaced it")

        // Candidate B MUST remain UNMERGED (epoch 0, hasPendingCommit == true) AND A's evidence MUST survive!
        let loadedB = try h.client.loadGroup(with: cid.rawValue)
        XCTAssertEqual(loadedB.epoch(), 0, "Candidate B MUST NOT be merged by A's confirmation")
        XCTAssertTrue(loadedB.hasPendingCommit(), "Candidate B pending commit MUST remain intact")
        let scope = MlsBootstrapOperationCoordinator.ScopeKey(
            userId: "alice", deviceId: devId, projectId: proj, targetKey: "enable:\(cid.rawValue)"
        )
        XCTAssertEqual(h.repo.mlsBootstrapCoordinator.getStaged(scope: scope)?.acceptedAwaitingLocalInstall, true)

        // 2. Operational replacement candidate B (epoch 1, DIFFERENT Leaf 0) when restoring acceptedAwaitingLocalInstall -> REJECTED!
        try h.repo.mergePendingCommit(in: cid)
        XCTAssertEqual(try h.client.loadGroup(with: cid.rawValue).epoch(), 1)
        let expOpReplace = expectation(description: "operational replacement B rejected")
        h.updater.enableEncryption(in: cid) { err in
            XCTAssertNotNil(err, "Operational replacement candidate B MUST NOT satisfy A's acceptedAwaitingLocalInstall")
            expOpReplace.fulfill()
        }
        wait(for: [expOpReplace], timeout: 5)
        XCTAssertNotNil(h.repo.mlsBootstrapCoordinator.getStaged(scope: scope), "A's evidence MUST survive operational mismatch")

        // 3. Newer generation marker (`generation == 1`) & pending membership mutation BOTH reject install!
        let cidGen = try ChannelId(cid: "team:\(proj):gen-and-member-ios09")
        let h2 = try makeProductionHarness(userId: "alice", seedChannelCid: cidGen, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: h2.root)
            h2.defaults.removePersistentDomain(forName: h2.suite)
        }
        let dev2 = try XCTUnwrap(h2.client.currentDeviceId)
        let prepared2 = try h2.repo.prepareBootstrapMlsBundle(
            for: cidGen, memberKeypackages: [], expectedUserId: "alice",
            expectedDeviceId: dev2, verifyOwnership: { true }
        )
        // Pending membership mutation blocks install!
        let mStore = try h2.client.membershipMutationStore()
        try mStore.save(
            MlsMembershipMutation(
                accountId: "alice",
                cid: cidGen.rawValue,
                action: "add",
                targets: ["bob"],
                ghosts: [],
                groupId: prepared2.groupId,
                commit: prepared2.commitBundle.commit,
                welcome: Data(),
                ratchetTree: prepared2.ratchetTreeBytes,
                groupInfo: prepared2.groupInfo,
                epoch: 0,
                acknowledged: false,
                needsEpochSync: false,
                canRebase: false,
                supersededCommitHash: nil,
                kpScopeKey: nil,
                kpIdempotencyKey: nil
            )
        )
        XCTAssertThrowsError(
            try h2.repo.installAcceptedBootstrapCommit(
                cid: cidGen,
                expectedGroupId: prepared2.groupId,
                expectedRatchetTree: prepared2.ratchetTreeBytes,
                expectedGroupInfo: prepared2.groupInfo,
                acceptedEpoch: 1,
                expectedUserId: "alice",
                expectedDeviceId: dev2,
                verifyOwnership: { true }
            ),
            "Pending membership mutation MUST block bootstrap install"
        )
        try mStore.remove(cid: cidGen.rawValue)

        // Newer generation marker (`generation == 1`) blocks install!
        try h2.client.saveGenerationMarker(
            MlsClient.GroupGenerationMarker(
                cid: cidGen.rawValue,
                generation: 1,
                groupId: candB.groupId,
                epoch: 1,
                status: "active",
                operationId: "op-gen1",
                providerPath: nil
            )
        )
        XCTAssertThrowsError(
            try h2.repo.installAcceptedBootstrapCommit(
                cid: cidGen,
                expectedGroupId: prepared2.groupId,
                expectedRatchetTree: prepared2.ratchetTreeBytes,
                expectedGroupInfo: prepared2.groupInfo,
                acceptedEpoch: 1,
                expectedUserId: "alice",
                expectedDeviceId: dev2,
                verifyOwnership: { true }
            ),
            "Newer generation marker MUST block bootstrap install"
        )
    }

    /// B02-IOS-10: Lost enable ACK + peer epoch-1 message + intervening commit advancing server
    /// GroupInfo to epoch 2 -> restart with NO prior sync cursor reconciles cleanly:
    /// - `mlsFirstDecryptableEpoch == 1` (NOT `2`!)
    /// - Safe pre-enable sync anchor captures epoch-1 message & epoch-2 commit
    /// - Epoch-1 message decrypts (NEVER `preJoinHistorical` / terminally unavailable)
    /// - Local group advances to epoch 2 and reaches `.ready` after catch-up!
    func testAdvancedEpochEnableReconciliationPreservesEpoch1HistoryAndCatchesUpBeforeReady() throws {
        let proj = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let teamCid = try ChannelId(cid: "team:\(proj):advanced-epoch-ios10")
        let sharedDir = FileManager.default.temporaryDirectory.appendingPathComponent("b02-ios10-\(UUID().uuidString)")
        let sharedSuite = "b02.ios10.\(UUID().uuidString)"
        let h1 = try makeProductionHarness(userId: "alice", root: sharedDir, suiteName: sharedSuite, seedChannelCid: teamCid, seedMlsEnabled: false)
        defer {
            try? FileManager.default.removeItem(at: sharedDir)
            h1.defaults.removePersistentDomain(forName: sharedSuite)
        }

        // Bob has a real OpenMLS provider/identity and provides a real KeyPackage for Alice's enable!
        let bobProvider = Provider()
        let bobIdentity = try Identity(provider: bobProvider, userId: "bob")
        let bobKpBytes = try XCTUnwrap(try bobIdentity.keyPackages(provider: bobProvider, count: 1).first).toBytes()
        h1.api.nextConsumeEnableHandler = { cb in
            let obj: [String: Any] = [
                "members": [["user_id": "bob", "key_packages": [["key_package": bobKpBytes.base64EncodedString(), "device_id": "bob-dev"]]]],
                "outcomes": [["user_id": "bob", "outcome": "ok"]]
            ]
            cb(.success(try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: try! JSONSerialization.data(withJSONObject: obj))))
        }

        // Capture Alice's enable request body while returning a lost-ACK timeout!
        var capturedEnableBody: EnableEncryptionRequestBody?
        h1.api.nextEnableHandler = { body, cb in
            capturedEnableBody = body
            cb(.failure(URLError(.timedOut)))
        }
        let expLost = expectation(description: "lost enable ACK")
        h1.updater.enableEncryption(in: teamCid) { err in
            XCTAssertNotNil(err)
            expLost.fulfill()
        }
        wait(for: [expLost], timeout: 5)
        let enableBody = try XCTUnwrap(capturedEnableBody)
        XCTAssertEqual(try h1.client.loadGroup(with: teamCid.rawValue).epoch(), 0)

        // Meanwhile on server: enable WAS committed -> Bob joins from Welcome (epoch 1),
        // sends an epoch-1 message, and commits a self-update advancing GroupInfo to epoch 2!
        let welcomeData = Data(enableBody.welcome)
        let treeData = Data(enableBody.ratchetTree)
        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: welcomeData,
            ratchetTree: try RatchetTree.fromBytes(data: treeData)
        )
        XCTAssertEqual(bobGroup.epoch(), 1)
        let msg1Plaintext = try JSONEncoder().encode(E2ePayload(text: "Epoch-1 creator history alive!", attachments: [], stickerUrl: nil))
        let msg1Ciphertext = try bobGroup.createMessage(provider: bobProvider, sender: bobIdentity, plaintext: msg1Plaintext)
        try bobGroup.saveState(provider: bobProvider)

        // Bob advances group to epoch 2 via selfUpdate commit!
        let commitBundle2 = try bobGroup.selfUpdate(provider: bobProvider, sender: bobIdentity)
        try bobGroup.mergePendingCommit(provider: bobProvider)
        try bobGroup.saveState(provider: bobProvider)
        XCTAssertEqual(bobGroup.epoch(), 2)
        let epoch2GroupInfo = try bobGroup.exportGroupInfo(provider: bobProvider, sender: bobIdentity, withRatchetTree: true)

        // Simulate app restart with NO prior sync cursor!
        h1.repo.reset()
        let h2 = try makeProductionHarness(userId: "alice", root: sharedDir, suiteName: sharedSuite, seedChannelCid: teamCid, seedMlsEnabled: false)
        // Seed channel createdAt well in the past (before epoch-1 message and epoch-2 commit)
        let msg1Id = "11111111-1111-4111-8111-111111111101"
        let commit2Id = "11111111-1111-4111-8111-111111111102"
        let msg1At = "2026-12-20T00:05:00Z"
        let commit2At = "2026-12-20T00:06:00Z"
        // Seed generation-0 recovery control (normal pre-enable state) so that ONLY
        // `bootstrapCatchupTargetEpochs` holds readiness out of `.ready` during catch-up,
        // proving catch-up gates `.ready` and promotes to `.ready` once epoch 2 is reached.
        let recControl = try JSONDecoder().decode(
            MlsRecoveryControl.self,
            from: JSONSerialization.data(withJSONObject: [
                "incident_id": "00000000-0000-4000-8000-000000000001",
                "recovery_action": "none",
                "recovery_revision": "1",
                "repair_retry_until": NSNull()
            ])
        )
        let aliceId2 = try XCTUnwrap(h2.client.identity)
        let aliceSigner2 = SHA256.hash(data: aliceId2.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        let recCp = MlsRecoveryControlCheckpoint(
            userId: "alice",
            deviceId: try XCTUnwrap(h2.client.currentDeviceId),
            signerSha256: aliceSigner2,
            cid: teamCid.rawValue,
            generation: 0,
            groupId: nil,
            control: recControl
        )
        _ = try h2.client.recoveryControlStore().observe(recCp, assertCurrent: {})
        try h2.db.writeAndWait { session in
            if let ch = session.channel(cid: teamCid) {
                ch.createdAt = ISO8601DateFormatter().date(from: "2026-12-20T00:00:00Z")!.bridgeDate
                ch.mlsGroupJoinedAt = nil
                ch.mlsFirstDecryptableEpoch = nil
            }
        }

        h2.api.nextEnableHandler = { _, cb in
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 400, message: "E2EE is already enabled on this channel")))
        }
        h2.api.nextGetGroupInfoHandler = { cid, cb in
            cb(.success(B02MockAPIClient.makeGroupInfoPayload(cid: cid, groupInfo: epoch2GroupInfo, epoch: 2)))
        }

        var observedReadinessDuringSync: E2eeChannelReadiness?
        var observedSyncCursorCreatedAt: String?
        h2.api.nextScopeSyncHandler = { body, cb in
            observedReadinessDuringSync = h2.repo.readiness(for: teamCid)
            observedSyncCursorCreatedAt = body.cursors[teamCid.rawValue]?.createdAt
            let eventsJson: [[String: Any]] = [
                [
                    "event_id": msg1Id,
                    "created_at": msg1At,
                    "type": "application",
                    "data": [
                        "id": msg1Id,
                        "cid": teamCid.rawValue,
                        "type": "regular",
                        "content_type": "mls",
                        "text": "",
                        "created_at": msg1At,
                        "updated_at": msg1At,
                        "user": ["id": "bob", "project_id": proj],
                        "mls_ciphertext": msg1Ciphertext.base64EncodedString(),
                        "mls_epoch": 1,
                        "group_generation": 0,
                        "e2ee_group_id": teamCid.rawValue
                    ]
                ],
                [
                    "event_id": commit2Id,
                    "created_at": commit2At,
                    "type": "protocol",
                    "data": [
                        "type": "commit",
                        "epoch": 2,
                        "group_generation": 0,
                        "user": ["id": "bob", "project_id": proj],
                        "created_at": commit2At,
                        "commit": commitBundle2.commit.base64EncodedString()
                    ]
                ]
            ]
            let payloadObj: [String: Any] = [
                "channels": [
                    teamCid.rawValue: [
                        "events": eventsJson,
                        "has_more": false,
                        "next_cursor": ["created_at": commit2At, "event_id": commit2Id]
                    ]
                ]
            ]
            let raw = try! JSONSerialization.data(withJSONObject: payloadObj)
            cb(.success(try! JSONDecoder.default.decode(E2eSyncPayload.self, from: raw)))
        }

        let expCatchup = expectation(description: "advanced-epoch reconciliation + catchup")
        h2.updater.enableEncryption(in: teamCid) { err in
            XCTAssertNil(err, "Advanced-epoch reconciliation must succeed: \(String(describing: err))")
            expCatchup.fulfill()
        }
        wait(for: [expCatchup], timeout: 5)

        XCTAssertEqual(h2.api.consumeEnableCount, 0, "Reconciliation MUST consume 0 additional KPs")
        XCTAssertNotEqual(observedReadinessDuringSync, .ready, "Readiness MUST NOT be .ready before catch-up finishes")
        XCTAssertNotNil(observedSyncCursorCreatedAt, "Initial sync cursor MUST be present for catch-up")
        XCTAssertTrue(
            (observedSyncCursorCreatedAt ?? "") <= msg1At,
            "Sync cursor (\(observedSyncCursorCreatedAt ?? "nil")) MUST NOT skip epoch-1 message at \(msg1At)"
        )

        var firstDecryptableEpoch: Int64?
        var decryptedText: String?
        h2.db.backgroundReadOnlyContext.performAndWait {
            firstDecryptableEpoch = ChannelDTO.load(cid: teamCid, context: h2.db.backgroundReadOnlyContext)?.mlsFirstDecryptableEpoch?.int64Value
            decryptedText = MessageDecryptDTO.load(messageId: msg1Id, context: h2.db.backgroundReadOnlyContext)?.text
        }
        XCTAssertEqual(firstDecryptableEpoch, 1, "Creator's mlsFirstDecryptableEpoch MUST remain 1 (NOT advanced epoch 2!)")
        XCTAssertEqual(decryptedText, "Epoch-1 creator history alive!", "Epoch-1 message MUST decrypt and NEVER become preJoinHistorical")
        XCTAssertEqual(try h2.client.loadGroup(with: teamCid.rawValue).epoch(), 2, "Intervening epoch-2 commit MUST be applied")
        XCTAssertEqual(h2.repo.readiness(for: teamCid), .ready, "Readiness MUST reach .ready once catch-up reaches epoch 2")
    }

    /// B02-IOS-11: Timed-out Team create for Alice+Bob, restart, then new create for same CID
    /// with Alice+Carol MUST NEVER transmit the old Bob payload! Identical retry for Alice+Bob
    /// preserves the exact staged bytes with 0 extra KP consumption!
    func testChangedRosterTeamCreateConflictNeverReplaysStalePayloadWhileIdenticalRetryReusesBytes() throws {
        let proj = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let teamCid = try ChannelId(cid: "team:\(proj):roster-conflict-ios11")
        let sharedDir = FileManager.default.temporaryDirectory.appendingPathComponent("b02-ios11-\(UUID().uuidString)")
        let sharedSuite = "b02.ios11.\(UUID().uuidString)"
        let h1 = try makeProductionHarness(userId: "alice", root: sharedDir, suiteName: sharedSuite)
        defer {
            try? FileManager.default.removeItem(at: sharedDir)
            h1.defaults.removePersistentDomain(forName: sharedSuite)
        }

        let bobProvider = Provider()
        let bobId = try Identity(provider: bobProvider, userId: "bob")
        let bobKp = try XCTUnwrap(try bobId.keyPackages(provider: bobProvider, count: 1).first).toBytes()
        h1.api.nextConsumeBatchHandler = { _, cb in
            let obj: [String: Any] = [
                "members": [["user_id": "bob", "key_packages": [["key_package": bobKp.base64EncodedString(), "device_id": "bob-dev"]]]],
                "outcomes": [["user_id": "bob", "outcome": "ok"]]
            ]
            cb(.success(try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: try! JSONSerialization.data(withJSONObject: obj))))
        }
        h1.api.nextCreateChannelHandler = { _, cb in
            cb(.failure(URLError(.timedOut)))
        }

        let bobDetail = ChannelEditDetailPayload(
            cid: teamCid, name: "Team", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil, gate: nil
        )
        let bobQuery = ChannelQuery(channelPayload: bobDetail, projectId: proj, mlsEnabled: true)
        let expTimeout = expectation(description: "bob create timed out")
        h1.updater.update(channelQuery: bobQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .success = res { XCTFail("Timed-out create must fail") }
            expTimeout.fulfill()
        }
        wait(for: [expTimeout], timeout: 5)
        let originalSubmittedQuery = try XCTUnwrap(h1.api.createChannelQueries.first)
        XCTAssertNil(originalSubmittedQuery.channelPayload?.commit, "B05 #6: bootstrap commit must be omitted on createChannel")
        let originalRatchetTree = try XCTUnwrap(originalSubmittedQuery.channelPayload?.ratchetTree)
        let originalGi = try XCTUnwrap(originalSubmittedQuery.channelPayload?.groupInfo)

        // Simulate app restart!
        h1.repo.reset()
        let h2 = try makeProductionHarness(userId: "alice", root: sharedDir, suiteName: sharedSuite)
        h2.api.nextGetGroupInfoHandler = { _, cb in
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 404, message: "not_found")))
        }

        // Request SAME Team CID with DIFFERENT roster (`["alice", "carol"]`) ->
        // MUST NEVER transmit Bob's stale payload and MUST return explicit pending/conflict error!
        let carolDetail = ChannelEditDetailPayload(
            cid: teamCid, name: "Team", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "carol"], invites: [], coolDownDuration: nil, filterWords: nil, gate: nil
        )
        let carolQuery = ChannelQuery(channelPayload: carolDetail, projectId: proj, mlsEnabled: true)
        let expConflict = expectation(description: "carol create returns conflict without sending bob payload")
        var conflictErr: Error?
        h2.updater.update(channelQuery: carolQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { conflictErr = err }
            else { XCTFail("Changed roster create must return explicit conflict/pending error") }
            expConflict.fulfill()
        }
        wait(for: [expConflict], timeout: 5)
        XCTAssertNotNil(conflictErr)
        XCTAssertEqual(h2.api.createChannelQueries.count, 0, "Changed roster request MUST NEVER transmit stale Alice+Bob payload!")
        XCTAssertEqual(h2.api.consumeBatchBodies.count, 0, "Changed roster conflict MUST NOT consume additional KPs")
        XCTAssertEqual(h2.api.getGroupInfoCalls, 1, "Conflict path reconciles read-only via GET /group_info")

        // Now perform IDENTICAL retry (`["alice", "bob"]`) -> MUST reuse EXACT original bytes with 0 extra KP consume!
        h2.api.nextCreateChannelHandler = { q, cb in
            cb(.success(B02MockAPIClient.makeChannelPayload(cid: q.cid!, mlsEnabled: true)))
        }
        h2.api.nextGetGroupInfoHandler = nil
        let expIdentical = expectation(description: "identical bob retry succeeds")
        h2.updater.update(channelQuery: bobQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Identical retry must succeed: \(err)") }
            expIdentical.fulfill()
        }
        wait(for: [expIdentical], timeout: 5)
        XCTAssertEqual(h2.api.consumeBatchBodies.count, 0, "Identical retry MUST consume 0 additional KPs")
        XCTAssertEqual(h2.api.createChannelQueries.count, 1)
        XCTAssertNil(h2.api.createChannelQueries[0].channelPayload?.commit, "B05 #6: identical retry must also omit bootstrap commit")
        XCTAssertEqual(h2.api.createChannelQueries[0].channelPayload?.ratchetTree, originalRatchetTree, "Identical retry MUST preserve exact ratchetTree bytes")
        XCTAssertEqual(h2.api.createChannelQueries[0].channelPayload?.groupInfo, originalGi, "Identical retry MUST preserve exact GroupInfo bytes")
        XCTAssertEqual(try h2.client.loadGroup(with: teamCid.rawValue).epoch(), 1)
    }
}
