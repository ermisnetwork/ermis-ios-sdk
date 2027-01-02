//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import XCTest
import open_mls_ios
@testable import ErmisChat

final class B08BatchExternalJoinTests: XCTestCase {

    // MARK: - Deterministic Helpers & Test Doubles

    private actor AsyncGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { cont in
                if isOpen {
                    cont.resume()
                } else {
                    waiters.append(cont)
                }
            }
        }

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let toResume = waiters
            waiters.removeAll()
            for cont in toResume {
                cont.resume()
            }
        }
    }

    private final class ThreadSafeBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initial: Value) {
            self.storage = initial
        }

        func withValue<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
        }

        var value: Value {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private final class MemorySecureStore: MlsDeviceIdSecureStoring {
        private let lock = NSLock()
        var values: [String: String] = [:]
        func load(userId: String) throws -> String? {
            lock.lock(); defer { lock.unlock() }
            return values[userId]
        }
        func save(deviceId: String, userId: String) throws {
            lock.lock(); defer { lock.unlock() }
            values[userId] = deviceId
        }
        func remove(userId: String) throws {
            lock.lock(); defer { lock.unlock() }
            values.removeValue(forKey: userId)
        }
    }

    private final class OpenMlsPeer {
        let provider = Provider()
        let identity: Identity
        let group: Group
        let cid: String

        init(cid: String, userId: String = "b08-peer") throws {
            self.cid = cid
            self.identity = try Identity(provider: provider, userId: userId)
            self.group = try Group.createWithCid(provider: provider, founder: identity, cid: cid)
            try group.saveState(provider: provider)
        }

        func groupInfoBytes() throws -> Data {
            try group.exportGroupInfo(provider: provider, sender: identity, withRatchetTree: true)
        }

        func processExternalCommit(_ commit: Data) throws {
            _ = try group.processMessage(provider: provider, msg: commit)
            try group.saveState(provider: provider)
        }

        func encryptMessage(text: String) throws -> Data {
            let payload = try JSONEncoder().encode(E2ePayload(text: text, attachments: [], stickerUrl: nil))
            let cipher = try group.createMessage(provider: provider, sender: identity, plaintext: payload)
            try group.saveState(provider: provider)
            return cipher
        }
    }

    private static let testProject = "11111111-1111-4111-8111-111111111111"
    private static let defaultAcceptedAt = "2027-01-01T00:00:00.123456Z"
    private static let defaultAcceptedAtSec: UInt64 = 1_798_761_600
    private static let defaultRejectedAt = "2027-01-01T00:00:00.654321Z"

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeCid(_ suffix: String, type: ChannelType = .team) throws -> ChannelId {
        try ChannelId(cid: "\(type.rawValue):\(testProject):\(suffix)")
    }

    private static func makeValidInlineReceipt(
        cid: String,
        operationId: String,
        generation: UInt64 = 0,
        epoch: UInt64 = 1,
        groupId: Data? = nil,
        commit: Data,
        groupInfo: Data,
        eventId: String = UUID().uuidString.lowercased(),
        acceptedAt: String = defaultAcceptedAt,
        acceptedAtSec: UInt64 = defaultAcceptedAtSec
    ) -> (InlineExternalJoinReceiptPayload, ExternalJoinAcceptanceCursorPayload) {
        let commitSha = sha256Hex(commit)
        let giSha = sha256Hex(groupInfo)
        let context: E2eeArchiveWire = .object([
            "version": .uint(1),
            "event_id": .string(eventId),
            "cid": .string(cid),
            "group_generation": .uint(generation),
            "epoch": .uint(epoch),
            "accepted_at": .uint(acceptedAtSec),
            "payload_sha256": .string(commitSha),
            "provenance": .string("bellboy_transition_v1")
        ])
        let receipt = InlineExternalJoinReceiptPayload(
            version: 1,
            operationId: operationId,
            cid: cid,
            state: "accepted",
            deliveryPending: false,
            groupGeneration: generation,
            epoch: epoch,
            groupId: generation > 0 ? groupId?.base64EncodedString() : nil,
            commitSha256: commitSha,
            groupInfoSha256: giSha,
            eventId: eventId,
            acceptedAt: acceptedAt,
            acceptanceContext: context
        )
        let cursor = ExternalJoinAcceptanceCursorPayload(
            createdAt: acceptedAt,
            eventId: eventId,
            ordering: ExternalJoinAcceptanceCursorPayload.canonicalOrdering,
            visibilityModel: "snapshot_read_committed_with_overlap",
            recommendedOverlapMs: 2_000
        )
        return (receipt, cursor)
    }

    private static func makeValidRejectedReceiptJSON(
        cid: String,
        operationId: String,
        generation: UInt64 = 0,
        epoch: UInt64 = 1,
        groupId: Data? = nil,
        commit: Data,
        groupInfo: Data,
        rejectionReason: String = "head_conflict",
        rejectedAt: String = defaultRejectedAt
    ) -> [String: Any] {
        [
            "version": 1,
            "operation_id": operationId,
            "cid": cid,
            "state": "rejected",
            "delivery_pending": false,
            "group_generation": generation,
            "epoch": epoch,
            "group_id": generation > 0 ? (groupId?.base64EncodedString() as Any) : NSNull(),
            "commit_sha256": sha256Hex(commit),
            "group_info_sha256": sha256Hex(groupInfo),
            "event_id": NSNull(),
            "acceptance_context": NSNull(),
            "rejection_reason": rejectionReason,
            "rejected_at": rejectedAt
        ]
    }

    private static func decodeRejectedReceipt(_ json: [String: Any]) throws -> BatchExternalJoinRejectedReceiptPayload {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder.default.decode(BatchExternalJoinRejectedReceiptPayload.self, from: data)
    }

    private final class MockBatchTransport: BatchExternalJoinTransport, @unchecked Sendable {
        var capabilitiesHandler: @Sendable () async -> ServerCapabilitiesPayload = {
            ServerCapabilitiesPayload(
                apiVersion: 1,
                features: .init(inlineExternalJoinReceipt: true, batchExternalJoin: true)
            )
        }
        var groupInfoBatchHandler: @Sendable (BatchGetGroupInfoRequestBody) async throws -> BatchGetGroupInfoResponseBody = { body in
            let results = body.channels.map { req in
                let gi = Data("gi:\(req.cid)".utf8)
                return BatchGroupInfoItemResult(
                    cid: req.cid,
                    status: "ok",
                    epoch: 0,
                    groupGeneration: 0,
                    groupId: nil,
                    groupInfo: gi.uint8Array,
                    groupInfoSha256: B08BatchExternalJoinTests.sha256Hex(gi),
                    isStale: false
                )
            }
            return BatchGetGroupInfoResponseBody(results: results, truncatedByByteBudget: false, nextOffset: nil)
        }
        var batchExternalJoinHandler: @Sendable (BatchExternalJoinRequestBody) async throws -> BatchExternalJoinResponseBody = { body in
            let results = body.items.map { item in
                let (receipt, cursor) = B08BatchExternalJoinTests.makeValidInlineReceipt(
                    cid: item.cid,
                    operationId: item.operationId,
                    generation: item.groupGeneration,
                    epoch: item.epoch,
                    groupId: item.groupId.map { Data($0) },
                    commit: Data(item.commit),
                    groupInfo: Data(item.groupInfo)
                )
                return BatchExternalJoinItemResult(
                    cid: item.cid,
                    operationId: item.operationId,
                    status: "accepted",
                    externalJoinReceipt: receipt,
                    acceptanceCursor: cursor
                )
            }
            return BatchExternalJoinResponseBody(results: results)
        }
        var receiptsBatchHandler: @Sendable (BatchExternalJoinReceiptsRequestBody) async throws -> BatchExternalJoinReceiptsResponseBody = { body in
            BatchExternalJoinReceiptsResponseBody(
                results: body.items.map {
                    BatchExternalJoinReceiptItemResult(
                        cid: $0.cid,
                        operationId: $0.operationId,
                        status: "not_found",
                        retryable: true
                    )
                }
            )
        }
        var singleReceiptHandler: @Sendable (BatchExternalJoinPreparedCandidate) async throws -> BatchExternalJoinSingleReceiptOutcome = { _ in
            .outcomeUnknown
        }
        var fallbackSingleHandler: @Sendable (BatchExternalJoinChannelDescriptor, Bool) async throws -> Void = { _, _ in }

        func fetchServerCapabilities() async -> ServerCapabilitiesPayload {
            await capabilitiesHandler()
        }

        func fetchGroupInfoBatch(_ body: BatchGetGroupInfoRequestBody) async throws -> BatchGetGroupInfoResponseBody {
            try await groupInfoBatchHandler(body)
        }

        func submitBatchExternalJoin(_ body: BatchExternalJoinRequestBody) async throws -> BatchExternalJoinResponseBody {
            try await batchExternalJoinHandler(body)
        }

        func fetchExternalJoinReceiptsBatch(
            _ body: BatchExternalJoinReceiptsRequestBody
        ) async throws -> BatchExternalJoinReceiptsResponseBody {
            try await receiptsBatchHandler(body)
        }

        func reconcileSingleExternalJoinReceipt(
            candidate: BatchExternalJoinPreparedCandidate
        ) async throws -> BatchExternalJoinSingleReceiptOutcome {
            try await singleReceiptHandler(candidate)
        }

        func fallbackSingleExternalJoin(
            descriptor: BatchExternalJoinChannelDescriptor,
            isForeground: Bool
        ) async throws {
            try await fallbackSingleHandler(descriptor, isForeground)
        }
    }

    private final class MockBatchStorage: BatchExternalJoinStorageAdapter, @unchecked Sendable {
        let lock = NSLock()
        var loadedCids = Set<String>()
        var committedCids: [String] = []
        var retiredCandidates: [(cid: String, operationId: String)] = []
        var discardedCandidates: [(cid: String, operationId: String)] = []
        var activePendingCandidates: [String: String] = [:] // cid -> operationId
        var preparedOperationIdsByCid: [String: [String]] = [:]
        var onCommit: (@Sendable (BatchExternalJoinPreparedCandidate) async throws -> Void)?

        func installedGeneration(for cid: ChannelId) async -> Int { 0 }

        func isGroupAlreadyLoaded(cid: ChannelId) async -> Bool {
            lock.lock(); defer { lock.unlock() }
            return loadedCids.contains(cid.rawValue)
        }

        func prepareCandidate(
            descriptor: BatchExternalJoinChannelDescriptor,
            groupInfo: BatchGroupInfoItemResult
        ) async throws -> BatchExternalJoinPreparedCandidate? {
            let cidRaw = descriptor.cid.rawValue
            let opId = UUID().uuidString.lowercased()
            let giData = Data(groupInfo.groupInfo ?? [])
            let commitData = Data("commit:\(cidRaw):\(opId)".utf8)
            let nextEpoch = (groupInfo.epoch ?? 0) + 1
            let gen = groupInfo.groupGeneration ?? 0
            let gid = groupInfo.groupId.map { Data($0) }

            lock.lock()
            if loadedCids.contains(cidRaw) {
                lock.unlock()
                return nil
            }
            activePendingCandidates[cidRaw] = opId
            preparedOperationIdsByCid[cidRaw, default: []].append(opId)
            lock.unlock()

            return BatchExternalJoinPreparedCandidate(
                descriptor: descriptor,
                operationId: opId,
                epoch: nextEpoch,
                groupGeneration: gen,
                groupId: gid,
                commit: commitData,
                groupInfo: giData
            )
        }

        func commitAcceptedCandidate(
            candidate: BatchExternalJoinPreparedCandidate,
            validation: E2eRepository.ValidatedInlineExternalJoinAcceptance,
            acceptanceCursor: ExternalJoinAcceptanceCursorPayload?,
            isForeground: Bool,
            wsConnectedAtStart: Bool,
            wsDisconnectGenAtStart: UInt64
        ) async throws {
            if let onCommit {
                try await onCommit(candidate)
            }
            lock.lock()
            loadedCids.insert(candidate.descriptor.cid.rawValue)
            committedCids.append(candidate.descriptor.cid.rawValue)
            activePendingCandidates.removeValue(forKey: candidate.descriptor.cid.rawValue)
            lock.unlock()
        }

        func retireRejectedCandidate(candidate: BatchExternalJoinPreparedCandidate) async throws {
            lock.lock()
            retiredCandidates.append((candidate.descriptor.cid.rawValue, candidate.operationId))
            activePendingCandidates.removeValue(forKey: candidate.descriptor.cid.rawValue)
            lock.unlock()
        }

        func discardUncommittedCandidate(candidate: BatchExternalJoinPreparedCandidate) async {
            lock.lock()
            discardedCandidates.append((candidate.descriptor.cid.rawValue, candidate.operationId))
            activePendingCandidates.removeValue(forKey: candidate.descriptor.cid.rawValue)
            lock.unlock()
        }

        func beginBulkBackgroundJoinTracking(
            cids: [ChannelId]
        ) async -> (wsConnectedAtStart: Bool, wsDisconnectGenAtStart: UInt64) {
            (true, 0)
        }

        func endBulkBackgroundJoinTracking(cids: [ChannelId]) async {}
    }

    // MARK: - Test 1: Capabilities, DTO Codable Roundtrips & Strict 14-Field Rejection Validator

    func testCapabilitiesAndFrozenBatchDTOsAndStrict14FieldRejectedReceiptValidation() throws {
        // 1. Capabilities decoding (`batch_external_join` defaults to false when absent).
        let capsTrue = try JSONDecoder.default.decode(
            ServerCapabilitiesPayload.self,
            from: Data(#"{"api_version":1,"features":{"inline_external_join_receipt":true,"batch_external_join":true}}"#.utf8)
        )
        XCTAssertTrue(capsTrue.features.batchExternalJoin)
        XCTAssertTrue(capsTrue.features.inlineExternalJoinReceipt)

        let capsOmitted = try JSONDecoder.default.decode(
            ServerCapabilitiesPayload.self,
            from: Data(#"{"api_version":1,"features":{"inline_external_join_receipt":true}}"#.utf8)
        )
        XCTAssertFalse(capsOmitted.features.batchExternalJoin)
        XCTAssertFalse(ServerCapabilitiesPayload.fallback.features.batchExternalJoin)

        // 2. Request DTO wire encoding matches frozen DEC084 schema verbatim.
        let opId = UUID().uuidString.lowercased()
        let cid = "team:\(Self.testProject):ch-1"
        let commit = Data("mls-external-commit".utf8)
        let gi = Data("mls-group-info".utf8)
        let gid = Data([0x01, 0x02, 0x03, 0x04])

        let joinReq = BatchExternalJoinRequestBody(items: [
            BatchExternalJoinItemRequest(
                cid: cid,
                projectId: Self.testProject,
                operationId: opId,
                epoch: 11,
                groupGeneration: 1,
                groupId: gid,
                commit: commit,
                groupInfo: gi
            )
        ])
        let encodedJoin = try JSONEncoder.ermis.encode(joinReq)
        let joinJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedJoin) as? [String: Any])
        let itemsJSON = try XCTUnwrap(joinJSON["items"] as? [[String: Any]])
        XCTAssertEqual(itemsJSON.count, 1)
        XCTAssertEqual(itemsJSON[0]["cid"] as? String, cid)
        XCTAssertEqual(itemsJSON[0]["project_id"] as? String, Self.testProject)
        XCTAssertEqual(itemsJSON[0]["operation_id"] as? String, opId)
        XCTAssertEqual(itemsJSON[0]["epoch"] as? Int, 11)
        XCTAssertEqual(itemsJSON[0]["group_generation"] as? Int, 1)
        XCTAssertEqual(itemsJSON[0]["group_id"] as? String, gid.base64EncodedString())
        XCTAssertEqual(itemsJSON[0]["commit"] as? String, commit.base64EncodedString())
        XCTAssertEqual(itemsJSON[0]["group_info"] as? String, gi.base64EncodedString())

        // 3. Strict 14-field canonical rejected_receipt validation.
        let validJSON = Self.makeValidRejectedReceiptJSON(
            cid: cid,
            operationId: opId,
            generation: 1,
            epoch: 11,
            groupId: gid,
            commit: commit,
            groupInfo: gi
        )
        let validReceipt = try Self.decodeRejectedReceipt(validJSON)
        XCTAssertTrue(
            E2eRepository.validateBatchExternalJoinRejectedReceipt(
                validReceipt,
                expectedOperationId: opId,
                expectedCid: cid,
                expectedGeneration: 1,
                expectedEpoch: 11,
                expectedGroupId: gid,
                expectedCommitSha256: Self.sha256Hex(commit),
                expectedGroupInfoSha256: Self.sha256Hex(gi)
            )
        )

        // Mutating OR omitting ANY of the 14 canonical fields MUST fail validation.
        let tamperMutations: [(String, ([String: Any]) -> [String: Any])] = [
            ("version_wrong", { var j = $0; j["version"] = 2; return j }),
            ("operation_id_wrong", { var j = $0; j["operation_id"] = UUID().uuidString.lowercased(); return j }),
            ("cid_wrong", { var j = $0; j["cid"] = "team:\(Self.testProject):other"; return j }),
            ("state_wrong", { var j = $0; j["state"] = "accepted"; return j }),
            ("delivery_pending_true", { var j = $0; j["delivery_pending"] = true; return j }),
            ("generation_wrong", { var j = $0; j["group_generation"] = 2; return j }),
            ("epoch_wrong", { var j = $0; j["epoch"] = 12; return j }),
            ("group_id_wrong", { var j = $0; j["group_id"] = Data([9, 9]).base64EncodedString(); return j }),
            ("commit_sha_wrong", { var j = $0; j["commit_sha256"] = String(repeating: "0", count: 64); return j }),
            ("gi_sha_wrong", { var j = $0; j["group_info_sha256"] = String(repeating: "f", count: 64); return j }),
            ("event_id_non_null", { var j = $0; j["event_id"] = UUID().uuidString.lowercased(); return j }),
            ("event_id_missing_key", { var j = $0; j.removeValue(forKey: "event_id"); return j }),
            ("acceptance_context_non_null", { var j = $0; j["acceptance_context"] = ["version": 1]; return j }),
            ("acceptance_context_missing_key", { var j = $0; j.removeValue(forKey: "acceptance_context"); return j }),
            ("rejection_reason_wrong", { var j = $0; j["rejection_reason"] = "other_reason"; return j }),
            ("rejected_at_invalid", { var j = $0; j["rejected_at"] = "not-a-timestamp"; return j })
        ]

        for (label, mutate) in tamperMutations {
            let tampered = try Self.decodeRejectedReceipt(mutate(validJSON))
            XCTAssertFalse(
                E2eRepository.validateBatchExternalJoinRejectedReceipt(
                    tampered,
                    expectedOperationId: opId,
                    expectedCid: cid,
                    expectedGeneration: 1,
                    expectedEpoch: 11,
                    expectedGroupId: gid,
                    expectedCommitSha256: Self.sha256Hex(commit),
                    expectedGroupInfoSha256: Self.sha256Hex(gi)
                ),
                "Tampered rejected_receipt case '\(label)' MUST fail 14-field validation"
            )
        }
    }

    // MARK: - Test 2: Dynamic Batch Packing, Constrained NSE/Low-RAM Profile, Parent -> Gated Topic, 413 Split & Pagination

    func testDynamicBatchPackingConstrainedProfileParentBeforeTopicAnd413SplitAndPagination() async throws {
        // 1. Constrained profile detection (iOS NSE & low RAM < 3 GiB).
        XCTAssertEqual(
            BatchExternalJoinProfile.detect(isAppExtension: true, physicalMemoryBytes: 8 * 1024 * 1024 * 1024, isLowPowerModeEnabled: false),
            .constrained
        )
        XCTAssertEqual(
            BatchExternalJoinProfile.detect(isAppExtension: false, physicalMemoryBytes: 2 * 1024 * 1024 * 1024, isLowPowerModeEnabled: false),
            .constrained
        )
        XCTAssertEqual(
            BatchExternalJoinProfile.detect(isAppExtension: false, physicalMemoryBytes: 6 * 1024 * 1024 * 1024, isLowPowerModeEnabled: false),
            .standard
        )

        let constrainedCfg = BatchExternalJoinConfig(profile: .constrained)
        XCTAssertTrue((10...15).contains(constrainedCfg.maxItemsPerBatch))
        XCTAssertLessThanOrEqual(constrainedCfg.maxRequestBytes, 2 * 1024 * 1024)
        XCTAssertLessThanOrEqual(constrainedCfg.maxResponseBytes, 2 * 1024 * 1024)

        // 2. Byte-budget packing (NEVER hardcode 25): 10 candidates with 600 KiB GroupInfo each under 2 MiB constrained cap.
        let largeCandidates: [BatchExternalJoinPreparedCandidate] = try (0..<10).map { idx in
            let cid = try Self.makeCid("large-\(idx)")
            return BatchExternalJoinPreparedCandidate(
                descriptor: BatchExternalJoinChannelDescriptor(cid: cid, sortRank: idx),
                operationId: UUID().uuidString.lowercased(),
                epoch: 1,
                groupGeneration: 0,
                groupId: nil,
                commit: Data(repeating: 0x11, count: 4 * 1024),
                groupInfo: Data(repeating: 0x22, count: 600 * 1024) // ~800 KiB base64 each -> max 2 per 2 MiB batch
            )
        }
        let packedLarge = BatchExternalJoinPackager.packExternalJoinBatches(largeCandidates, config: constrainedCfg)
        XCTAssertGreaterThanOrEqual(packedLarge.count, 5, "Large payloads must pack strictly within 2 MiB byte budget, never hardcoded 12/25")
        XCTAssertTrue(packedLarge.allSatisfy { $0.count <= 2 })
        XCTAssertEqual(packedLarge.flatMap { $0 }.count, 10)

        // 3. Parent -> Gated Topic dependency ordering & waves + 413 auto-halving + GI pagination.
        let parentA = try Self.makeCid("parent-a", type: .team)
        let parentB = try Self.makeCid("parent-b", type: .team)
        let topicA1 = try Self.makeCid("topic-a1", type: .topic)
        let topicA2 = try Self.makeCid("topic-a2", type: .topic)
        let topicB1 = try Self.makeCid("topic-b1", type: .topic)

        // Intentionally feed gated topics BEFORE their parents with better sortRank!
        let mixedDescriptors = [
            BatchExternalJoinChannelDescriptor(cid: topicA1, parentCid: parentA.rawValue, isGatedTopic: true, sortRank: 0),
            BatchExternalJoinChannelDescriptor(cid: topicB1, parentCid: parentB.rawValue, isGatedTopic: true, sortRank: 1),
            BatchExternalJoinChannelDescriptor(cid: topicA2, parentCid: parentA.rawValue, isGatedTopic: true, sortRank: 2),
            BatchExternalJoinChannelDescriptor(cid: parentB, isGatedTopic: false, sortRank: 3),
            BatchExternalJoinChannelDescriptor(cid: parentA, isGatedTopic: false, sortRank: 4)
        ]

        let ordered = BatchExternalJoinPackager.orderParentBeforeGatedTopics(mixedDescriptors)
        let firstTopicIndex = try XCTUnwrap(ordered.firstIndex(where: \.isGatedTopic))
        let lastParentIndex = try XCTUnwrap(ordered.lastIndex(where: { !$0.isGatedTopic }))
        XCTAssertLessThan(lastParentIndex, firstTopicIndex, "All parents must precede gated child topics")

        // Execute coordinator: GI truncates with `truncated_by_byte_budget: true, next_offset: 1`;
        // batch_external_join returns HTTP 413 on any batch with `items.count > 1` -> auto-halves!
        let transport = MockBatchTransport()
        let storage = MockBatchStorage()
        let scheduler = UnifiedSyncScheduler()
        let recordedJoinOrder = ThreadSafeBox<[String]>([])
        let giTruncationCalls = ThreadSafeBox<Int>(0)
        let simulated413Count = ThreadSafeBox<Int>(0)

        transport.groupInfoBatchHandler = { body in
            let callNum = giTruncationCalls.withValue { $0 += 1; return $0 }
            // Truncate on first page whenever > 1 channel requested.
            if body.channels.count > 1 && (callNum == 1 || callNum == 3) {
                let first = body.channels[0]
                let gi = Data("gi:\(first.cid)".utf8)
                return BatchGetGroupInfoResponseBody(
                    results: [
                        BatchGroupInfoItemResult(
                            cid: first.cid,
                            status: "ok",
                            epoch: 0,
                            groupGeneration: 0,
                            groupId: nil,
                            groupInfo: gi.uint8Array,
                            groupInfoSha256: Self.sha256Hex(gi),
                            isStale: false
                        )
                    ],
                    truncatedByByteBudget: true,
                    nextOffset: 1
                )
            }
            return BatchGetGroupInfoResponseBody(
                results: body.channels.map { req in
                    let gi = Data("gi:\(req.cid)".utf8)
                    return BatchGroupInfoItemResult(
                        cid: req.cid,
                        status: "ok",
                        epoch: 0,
                        groupGeneration: 0,
                        groupId: nil,
                        groupInfo: gi.uint8Array,
                        groupInfoSha256: Self.sha256Hex(gi),
                        isStale: false
                    )
                },
                truncatedByByteBudget: false,
                nextOffset: nil
            )
        }

        transport.batchExternalJoinHandler = { body in
            if body.items.count > 1 {
                simulated413Count.withValue { $0 += 1 }
                throw ClientError(with: ErmisApiError(
                    type: .inputNotCorrect,
                    statusCode: 413,
                    message: "Request body exceeds accepted limit",
                    reason: "payload_too_large"
                ))
            }
            recordedJoinOrder.withValue { $0.append(contentsOf: body.items.map(\.cid)) }
            return BatchExternalJoinResponseBody(results: body.items.map { item in
                let (receipt, cursor) = Self.makeValidInlineReceipt(
                    cid: item.cid,
                    operationId: item.operationId,
                    generation: item.groupGeneration,
                    epoch: item.epoch,
                    groupId: item.groupId.map { Data($0) },
                    commit: Data(item.commit),
                    groupInfo: Data(item.groupInfo)
                )
                return BatchExternalJoinItemResult(
                    cid: item.cid,
                    operationId: item.operationId,
                    status: "accepted",
                    externalJoinReceipt: receipt,
                    acceptanceCursor: cursor
                )
            })
        }

        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard),
            transport: transport,
            storage: storage,
            scheduler: scheduler
        )
        let report = await coordinator.execute(
            channels: mixedDescriptors,
            explicitForegroundCids: [],
            autoSelectTopForeground: false
        )

        XCTAssertTrue(report.usedBatchMode)
        XCTAssertGreaterThanOrEqual(report.split413Count, 2, "413 must trigger auto-halving split retry")
        XCTAssertGreaterThanOrEqual(simulated413Count.value, 2)
        XCTAssertEqual(report.batchReceiptRequests, 0, "0 receipt polling on happy path")
        XCTAssertEqual(report.outcomesByCid.count, 5)
        for desc in mixedDescriptors {
            XCTAssertEqual(report.outcomesByCid[desc.cid.rawValue], .accepted)
        }

        // Verify ALL parents executed & committed strictly BEFORE ANY gated child topic!
        let joinOrder = recordedJoinOrder.value
        XCTAssertEqual(joinOrder.count, 5)
        let parentIndices = [parentA.rawValue, parentB.rawValue].compactMap { joinOrder.firstIndex(of: $0) }
        let topicIndices = [topicA1.rawValue, topicA2.rawValue, topicB1.rawValue].compactMap { joinOrder.firstIndex(of: $0) }
        XCTAssertEqual(parentIndices.count, 2)
        XCTAssertEqual(topicIndices.count, 3)
        XCTAssertLessThan(parentIndices.max()!, topicIndices.min()!, "Parent wave MUST finish before gated child topics submit")
    }

    // MARK: - Test 3: Foreground-First Split (`P0` Preempts `P3` Batch + SessionEpoch Cancellation)

    func testForegroundFirstSplitP0PreemptsP3BatchAndHonorsSessionEpochCancellation() async throws {
        let scheduler = UnifiedSyncScheduler(
            config: UnifiedSyncSchedulerConfig(maxTotalSlots: 4, reservedForegroundSlots: 2)
        )
        let transport = MockBatchTransport()
        let storage = MockBatchStorage()

        let bgStartedGate = AsyncGate()
        let releaseBgGate = AsyncGate()
        let fgFinishedWhileBgBlocked = ThreadSafeBox<Bool>(false)
        let bgBatchCalls = ThreadSafeBox<Int>(0)

        let channels: [BatchExternalJoinChannelDescriptor] = try (0..<30).map { idx in
            BatchExternalJoinChannelDescriptor(
                cid: try Self.makeCid("ch-\(idx)"),
                sortRank: idx
            )
        }
        let selectedFgCid = channels[29].cid.rawValue

        transport.groupInfoBatchHandler = { body in
            let call = bgBatchCalls.withValue { $0 += 1; return $0 }
            if call == 1 {
                await bgStartedGate.open()
                await releaseBgGate.wait()
            }
            return BatchGetGroupInfoResponseBody(
                results: body.channels.map { req in
                    let gi = Data("gi:\(req.cid)".utf8)
                    return BatchGroupInfoItemResult(
                        cid: req.cid,
                        status: "ok",
                        epoch: 0,
                        groupGeneration: 0,
                        groupId: nil,
                        groupInfo: gi.uint8Array,
                        groupInfoSha256: Self.sha256Hex(gi),
                        isStale: false
                    )
                }
            )
        }

        transport.fallbackSingleHandler = { descriptor, isForeground in
            XCTAssertTrue(isForeground, "Selected foreground channel must execute via P0 foreground path")
            XCTAssertEqual(descriptor.cid.rawValue, selectedFgCid)
            // Wait until background P3 batch is actively occupying a background slot, then prove P0 completes!
            await bgStartedGate.wait()
            fgFinishedWhileBgBlocked.withValue { $0 = true }
            await releaseBgGate.open()
        }

        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard, maxItemsPerBatch: 10),
            transport: transport,
            storage: storage,
            scheduler: scheduler
        )
        let report = await coordinator.execute(
            channels: channels,
            explicitForegroundCids: [selectedFgCid],
            autoSelectTopForeground: false
        )

        XCTAssertTrue(fgFinishedWhileBgBlocked.value, "P0 Reserved Foreground Slot must preempt blocked P3 background batch")
        XCTAssertEqual(report.foregroundCids, [selectedFgCid])
        XCTAssertEqual(report.backgroundCids.count, 29)
        XCTAssertEqual(report.outcomesByCid[selectedFgCid], .accepted)
        for idx in 0..<29 {
            XCTAssertEqual(report.outcomesByCid[channels[idx].cid.rawValue], .accepted)
        }

        // Verify sessionEpoch cancellation aborts in-flight P3 batches with 0 stale commits!
        let cancelTransport = MockBatchTransport()
        let cancelStorage = MockBatchStorage()
        let enteredBatchGate = AsyncGate()
        let neverFinishGate = AsyncGate()

        cancelTransport.groupInfoBatchHandler = { _ in
            await enteredBatchGate.open()
            await neverFinishGate.wait()
            throw CancellationError()
        }

        let cancelCoordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard),
            transport: cancelTransport,
            storage: cancelStorage,
            scheduler: scheduler
        )
        let runTask = Task {
            await cancelCoordinator.execute(
                channels: Array(channels.prefix(5)),
                explicitForegroundCids: [],
                autoSelectTopForeground: false
            )
        }
        await enteredBatchGate.wait()
        await scheduler.advanceSessionEpoch(reason: "logout_during_batch_join")
        let cancelledReport = await runTask.value
        await neverFinishGate.open()

        XCTAssertEqual(cancelStorage.committedCids.count, 0, "Cancelled session epoch must commit 0 groups")
        for idx in 0..<5 {
            XCTAssertEqual(cancelledReport.outcomesByCid[channels[idx].cid.rawValue], .cancelled)
        }
    }

    // MARK: - Test 4: Startup Overlap (`async let`) & Streaming Persist Pipelining

    func testStartupOverlapAndStreamingPersistPipelining() async throws {
        // 1. Startup Overlap: provider init + channel_query run concurrently via `async let`.
        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)

        let initEntered = AsyncGate()
        let queryEntered = AsyncGate()
        let bothOverlapped = ThreadSafeBox<Bool>(false)

        let queryResult: [String] = try await BatchExternalJoinCoordinator.overlapProviderInitAndChannelQuery(
            telemetry: telemetry,
            initializeProvider: {
                await initEntered.open()
                // Prove both tasks are actively executing at the exact same instant!
                await queryEntered.wait()
                bothOverlapped.withValue { $0 = true }
            },
            fetchChannelQuery: {
                await queryEntered.open()
                await initEntered.wait()
                return ["team:p:1", "team:p:2"]
            }
        )
        XCTAssertTrue(bothOverlapped.value, "Provider init and channel_query MUST execute concurrently via async let")
        XCTAssertEqual(queryResult, ["team:p:1", "team:p:2"])

        let snap = telemetry.snapshot()
        XCTAssertEqual(snap.phaseSummary[StartupPhase.wasmOrNativeInit.rawValue]?.count, 1)
        XCTAssertEqual(snap.phaseSummary[StartupPhase.channelQuery.rawValue]?.count, 1)

        // 2. Streaming Persist: Batch 1's network POST dispatches WHILE Batch 0's local DB commit is blocked!
        let scheduler = UnifiedSyncScheduler()
        let transport = MockBatchTransport()
        let storage = MockBatchStorage()

        let batch0CommitStarted = AsyncGate()
        let batch1DispatchedWhileBatch0Persisting = AsyncGate()
        let batch1SawConcurrentPersist = ThreadSafeBox<Bool>(false)
        let joinBatchCallCount = ThreadSafeBox<Int>(0)

        let channels: [BatchExternalJoinChannelDescriptor] = try (0..<6).map { idx in
            BatchExternalJoinChannelDescriptor(cid: try Self.makeCid("stream-\(idx)"), sortRank: idx)
        }

        storage.onCommit = { candidate in
            if candidate.descriptor.cid.rawValue == channels[0].cid.rawValue {
                await batch0CommitStarted.open()
                // Hold Batch 0 local commit until Batch 1's HTTP request arrives!
                await batch1DispatchedWhileBatch0Persisting.wait()
            }
        }

        transport.batchExternalJoinHandler = { body in
            let call = joinBatchCallCount.withValue { $0 += 1; return $0 }
            if call == 2 {
                // Batch 1 arrived — wait for Batch 0's commit to be actively in-flight to prove pipelining!
                await batch0CommitStarted.wait()
                batch1SawConcurrentPersist.withValue { $0 = true }
                await batch1DispatchedWhileBatch0Persisting.open()
            }
            return BatchExternalJoinResponseBody(results: body.items.map { item in
                let (receipt, cursor) = Self.makeValidInlineReceipt(
                    cid: item.cid,
                    operationId: item.operationId,
                    generation: item.groupGeneration,
                    epoch: item.epoch,
                    groupId: item.groupId.map { Data($0) },
                    commit: Data(item.commit),
                    groupInfo: Data(item.groupInfo)
                )
                return BatchExternalJoinItemResult(
                    cid: item.cid,
                    operationId: item.operationId,
                    status: "accepted",
                    externalJoinReceipt: receipt,
                    acceptanceCursor: cursor
                )
            })
        }

        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard, maxItemsPerBatch: 3),
            transport: transport,
            storage: storage,
            scheduler: scheduler,
            telemetry: telemetry
        )
        let report = await coordinator.execute(
            channels: channels,
            explicitForegroundCids: [],
            autoSelectTopForeground: false
        )

        XCTAssertTrue(batch1SawConcurrentPersist.value, "Batch 1 MUST dispatch concurrently while Batch 0 is persisting locally")
        XCTAssertEqual(report.streamingPersistBatchCount, 2)
        XCTAssertEqual(report.batchExternalJoinRequests, 2)
        XCTAssertEqual(report.batchReceiptRequests, 0, "Happy path MUST perform 0 receipt polling requests")
        XCTAssertEqual(report.singleReceiptFallbackCount, 0)
        XCTAssertEqual(telemetry.snapshot().phaseSummary[StartupPhase.receipt.rawValue]?.count ?? 0, 0)
        for ch in channels {
            XCTAssertEqual(report.outcomesByCid[ch.cid.rawValue], .accepted)
        }
    }

    // MARK: - Test 5: Partial Success, `epoch_stale` Selective Retry, Valid vs Tampered 14-Field `rejected_receipt`

    func testPartialSuccessEpochStaleSelectiveRetryAndTamperedRejectedReceiptRejection() async throws {
        let scheduler = UnifiedSyncScheduler()
        let transport = MockBatchTransport()
        let storage = MockBatchStorage()

        let cidAccepted = try Self.makeCid("accepted")
        let cidStale = try Self.makeCid("epoch-stale")
        let cidBanned = try Self.makeCid("banned")
        let cidTampered = try Self.makeCid("tampered-reject")
        let descriptors = [cidAccepted, cidStale, cidBanned, cidTampered].enumerated().map {
            BatchExternalJoinChannelDescriptor(cid: $1, sortRank: $0)
        }

        let giRequestsByRound = ThreadSafeBox<[[String]]>([])
        let joinRequestsByRound = ThreadSafeBox<[[String]]>([])
        let staleOpIdsSubmitted = ThreadSafeBox<[String]>([])

        transport.groupInfoBatchHandler = { body in
            let cids = body.channels.map(\.cid)
            let roundIdx = giRequestsByRound.withValue { $0.append(cids); return $0.count }
            return BatchGetGroupInfoResponseBody(results: body.channels.map { req in
                let epoch: UInt64 = (req.cid == cidStale.rawValue && roundIdx > 1) ? 5 : 1
                let gi = Data("gi:\(req.cid):r\(roundIdx)".utf8)
                return BatchGroupInfoItemResult(
                    cid: req.cid,
                    status: "ok",
                    epoch: epoch,
                    groupGeneration: 0,
                    groupId: nil,
                    groupInfo: gi.uint8Array,
                    groupInfoSha256: Self.sha256Hex(gi),
                    isStale: false
                )
            })
        }

        transport.batchExternalJoinHandler = { body in
            let cids = body.items.map(\.cid)
            let callNum = joinRequestsByRound.withValue { $0.append(cids); return $0.count }
            var results: [BatchExternalJoinItemResult] = []
            for item in body.items {
                if item.cid == cidStale.rawValue {
                    staleOpIdsSubmitted.withValue { $0.append(item.operationId) }
                }
                if callNum == 1 {
                    switch item.cid {
                    case cidAccepted.rawValue:
                        let (receipt, cursor) = Self.makeValidInlineReceipt(
                            cid: item.cid,
                            operationId: item.operationId,
                            epoch: item.epoch,
                            commit: Data(item.commit),
                            groupInfo: Data(item.groupInfo)
                        )
                        results.append(BatchExternalJoinItemResult(
                            cid: item.cid,
                            operationId: item.operationId,
                            status: "accepted",
                            externalJoinReceipt: receipt,
                            acceptanceCursor: cursor
                        ))
                    case cidStale.rawValue:
                        let rejectedJSON = Self.makeValidRejectedReceiptJSON(
                            cid: item.cid,
                            operationId: item.operationId,
                            epoch: item.epoch,
                            commit: Data(item.commit),
                            groupInfo: Data(item.groupInfo)
                        )
                        let rejected = try Self.decodeRejectedReceipt(rejectedJSON)
                        results.append(BatchExternalJoinItemResult(
                            cid: item.cid,
                            operationId: item.operationId,
                            status: "error",
                            rejectedReceipt: rejected,
                            errorCode: "epoch_stale",
                            expectedEpoch: 6,
                            message: "epoch_stale: expected 6",
                            retryable: true
                        ))
                    case cidBanned.rawValue:
                        results.append(BatchExternalJoinItemResult(
                            cid: item.cid,
                            operationId: item.operationId,
                            status: "error",
                            errorCode: "banned_from_channel",
                            message: "banned",
                            retryable: false
                        ))
                    case cidTampered.rawValue:
                        // Tamper: set non-null event_id! MUST NOT retire candidate!
                        var tamperedJSON = Self.makeValidRejectedReceiptJSON(
                            cid: item.cid,
                            operationId: item.operationId,
                            epoch: item.epoch,
                            commit: Data(item.commit),
                            groupInfo: Data(item.groupInfo)
                        )
                        tamperedJSON["event_id"] = UUID().uuidString.lowercased()
                        let tampered = try Self.decodeRejectedReceipt(tamperedJSON)
                        results.append(BatchExternalJoinItemResult(
                            cid: item.cid,
                            operationId: item.operationId,
                            status: "error",
                            rejectedReceipt: tampered,
                            errorCode: "epoch_stale",
                            expectedEpoch: 9,
                            message: "tampered",
                            retryable: true
                        ))
                    default:
                        XCTFail("Unexpected cid \(item.cid)")
                    }
                } else {
                    // Round 2: ONLY cidStale should be retried!
                    let (receipt, cursor) = Self.makeValidInlineReceipt(
                        cid: item.cid,
                        operationId: item.operationId,
                        epoch: item.epoch,
                        commit: Data(item.commit),
                        groupInfo: Data(item.groupInfo)
                    )
                    results.append(BatchExternalJoinItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "accepted",
                        externalJoinReceipt: receipt,
                        acceptanceCursor: cursor
                    ))
                }
            }
            return BatchExternalJoinResponseBody(results: results)
        }

        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard),
            transport: transport,
            storage: storage,
            scheduler: scheduler
        )
        let report = await coordinator.execute(
            channels: descriptors,
            explicitForegroundCids: [],
            autoSelectTopForeground: false
        )

        XCTAssertEqual(report.retryRoundsExecuted, 1)
        XCTAssertEqual(report.outcomesByCid[cidAccepted.rawValue], .accepted)
        XCTAssertEqual(report.outcomesByCid[cidStale.rawValue], .accepted)
        XCTAssertEqual(report.outcomesByCid[cidBanned.rawValue], .failedNonRetryable(code: "banned_from_channel"))
        XCTAssertEqual(report.outcomesByCid[cidTampered.rawValue], .failedTamperedReceipt)

        // Selective retry assertions: round 2 fetched GI & submitted ONLY cidStale!
        XCTAssertEqual(giRequestsByRound.value.count, 2)
        XCTAssertEqual(giRequestsByRound.value[1], [cidStale.rawValue], "Fresh GI must be fetched ONLY for retryable stale CID")
        XCTAssertEqual(joinRequestsByRound.value.count, 2)
        XCTAssertEqual(joinRequestsByRound.value[1], [cidStale.rawValue], "0 rejoin on accepted, 0 retry on banned/tampered")

        // Brand-new operation_id generated on retry after valid 14-field rejected_receipt retirement.
        XCTAssertEqual(staleOpIdsSubmitted.value.count, 2)
        XCTAssertNotEqual(staleOpIdsSubmitted.value[0], staleOpIdsSubmitted.value[1])

        // Valid 14-field rejected_receipt retired cidStale; tampered rejected_receipt preserved cidTampered!
        XCTAssertTrue(storage.retiredCandidates.contains { $0.cid == cidStale.rawValue })
        XCTAssertFalse(storage.retiredCandidates.contains { $0.cid == cidTampered.rawValue }, "Tampered rejected_receipt MUST NOT retire durable candidate")
        XCTAssertNotNil(storage.activePendingCandidates[cidTampered.rawValue], "Durable isolated candidate for tampered rejection must stay intact")
    }

    // MARK: - Test 6: Unknown-Outcome / Timeout Recovery via `receipts/batch` (Paginated + Single Fallback)

    func testTimeoutUnknownOutcomeRecoveryViaPaginatedReceiptsBatchAndSingleFallback() async throws {
        let scheduler = UnifiedSyncScheduler()
        let transport = MockBatchTransport()
        let storage = MockBatchStorage()

        let cidAccepted = try Self.makeCid("to-accepted")
        let cidRejected = try Self.makeCid("to-rejected")
        let cidNotFound = try Self.makeCid("to-not-found")
        let cidSingleFallback = try Self.makeCid("to-single-fallback")
        let descriptors = [cidAccepted, cidRejected, cidNotFound, cidSingleFallback].enumerated().map {
            BatchExternalJoinChannelDescriptor(cid: $1, sortRank: $0)
        }

        let capturedSubmittedItems = ThreadSafeBox<[String: BatchExternalJoinItemRequest]>([:])
        let joinCallCount = ThreadSafeBox<Int>(0)
        let resubmittedCids = ThreadSafeBox<[[String]]>([])
        let receiptBatchCalls = ThreadSafeBox<Int>(0)
        let singleReceiptCids = ThreadSafeBox<[String]>([])

        transport.batchExternalJoinHandler = { body in
            let call = joinCallCount.withValue { $0 += 1; return $0 }
            for item in body.items {
                capturedSubmittedItems.withValue { $0[item.cid] = item }
            }
            if call == 1 {
                // First batch POST times out -> unknown outcome!
                throw URLError(.timedOut)
            }
            resubmittedCids.withValue { $0.append(body.items.map(\.cid)) }
            return BatchExternalJoinResponseBody(results: body.items.map { item in
                let (receipt, cursor) = Self.makeValidInlineReceipt(
                    cid: item.cid,
                    operationId: item.operationId,
                    epoch: item.epoch,
                    commit: Data(item.commit),
                    groupInfo: Data(item.groupInfo)
                )
                return BatchExternalJoinItemResult(
                    cid: item.cid,
                    operationId: item.operationId,
                    status: "accepted",
                    externalJoinReceipt: receipt,
                    acceptanceCursor: cursor
                )
            })
        }

        // Paginate receipts/batch: page 1 returns first 2 items with `truncated_by_byte_budget: true, next_offset: 2`!
        transport.receiptsBatchHandler = { body in
            let call = receiptBatchCalls.withValue { $0 += 1; return $0 }
            let saved = capturedSubmittedItems.value

            func makeReceiptItem(_ q: BatchExternalJoinReceiptQueryItem) throws -> BatchExternalJoinReceiptItemResult {
                let item = try XCTUnwrap(saved[q.cid])
                switch q.cid {
                case cidAccepted.rawValue:
                    let (receipt, cursor) = Self.makeValidInlineReceipt(
                        cid: item.cid,
                        operationId: item.operationId,
                        epoch: item.epoch,
                        commit: Data(item.commit),
                        groupInfo: Data(item.groupInfo)
                    )
                    return BatchExternalJoinReceiptItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "accepted",
                        deliveryPending: false,
                        externalJoinReceipt: receipt,
                        acceptanceCursor: cursor
                    )
                case cidRejected.rawValue:
                    let rejJSON = Self.makeValidRejectedReceiptJSON(
                        cid: item.cid,
                        operationId: item.operationId,
                        epoch: item.epoch,
                        commit: Data(item.commit),
                        groupInfo: Data(item.groupInfo)
                    )
                    return BatchExternalJoinReceiptItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "rejected",
                        deliveryPending: false,
                        rejectedReceipt: try Self.decodeRejectedReceipt(rejJSON),
                        rejectionReason: "head_conflict",
                        rejectedAt: Self.defaultRejectedAt,
                        retryable: true
                    )
                case cidNotFound.rawValue:
                    return BatchExternalJoinReceiptItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "not_found",
                        deliveryPending: false,
                        retryable: true
                    )
                case cidSingleFallback.rawValue:
                    return BatchExternalJoinReceiptItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "error",
                        errorCode: "single_receipt_reconciliation_required",
                        message: "historical record",
                        retryable: true
                    )
                default:
                    XCTFail("Unexpected receipt query cid \(q.cid)")
                    return BatchExternalJoinReceiptItemResult(cid: q.cid, operationId: q.operationId, status: "not_found")
                }
            }

            if call == 1 && body.items.count == 4 {
                return BatchExternalJoinReceiptsResponseBody(
                    results: [try makeReceiptItem(body.items[0]), try makeReceiptItem(body.items[1])],
                    truncatedByByteBudget: true,
                    nextOffset: 2
                )
            }
            return BatchExternalJoinReceiptsResponseBody(
                results: try body.items.map(makeReceiptItem),
                truncatedByByteBudget: false,
                nextOffset: nil
            )
        }

        transport.singleReceiptHandler = { candidate in
            singleReceiptCids.withValue { $0.append(candidate.descriptor.cid.rawValue) }
            let (_, cursor) = Self.makeValidInlineReceipt(
                cid: candidate.descriptor.cid.rawValue,
                operationId: candidate.operationId,
                epoch: candidate.epoch,
                commit: candidate.commit,
                groupInfo: candidate.groupInfo
            )
            return .accepted(
                validation: .init(eventId: cursor.eventId, initialCursor: cursor.overlapAnchorCursor()),
                acceptanceCursor: cursor
            )
        }

        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard),
            transport: transport,
            storage: storage,
            scheduler: scheduler
        )
        let report = await coordinator.execute(
            channels: descriptors,
            explicitForegroundCids: [],
            autoSelectTopForeground: false
        )

        // All 4 channels recover cleanly with ZERO duplicate commits on already-accepted items!
        for desc in descriptors {
            XCTAssertEqual(report.outcomesByCid[desc.cid.rawValue], .accepted)
        }
        XCTAssertEqual(report.batchReceiptRequests, 2, "Paginated receipts/batch must follow next_offset=2")
        XCTAssertEqual(report.singleReceiptFallbackCount, 1)
        XCTAssertEqual(singleReceiptCids.value, [cidSingleFallback.rawValue])

        let allResubmitted = resubmittedCids.value.flatMap { $0 }
        XCTAssertFalse(allResubmitted.contains(cidAccepted.rawValue), "Accepted channel MUST NOT be re-submitted (0 duplicate commits)")
        XCTAssertFalse(allResubmitted.contains(cidSingleFallback.rawValue), "Single-receipt accepted channel MUST NOT be re-submitted")
        XCTAssertTrue(allResubmitted.contains(cidNotFound.rawValue), "not_found channel must safely re-submit")
        XCTAssertTrue(allResubmitted.contains(cidRejected.rawValue), "rejected channel must retry with fresh GI & new operation_id")
        XCTAssertEqual(storage.preparedOperationIdsByCid[cidRejected.rawValue]?.count, 2)
    }

    // MARK: - Test 7: Capability Fallback (`batch_external_join = false`, `503 mls_rollout_disabled`, `404`)

    func testCapabilityFallbackWhenDisabledOr503RolloutDisabledOr404() async throws {
        let scheduler = UnifiedSyncScheduler()
        let descriptors: [BatchExternalJoinChannelDescriptor] = try (0..<4).map { idx in
            BatchExternalJoinChannelDescriptor(cid: try Self.makeCid("fb-\(idx)"), sortRank: idx)
        }

        // Case A: capabilities.features.batchExternalJoin == false -> 0 batch HTTP calls, clean single fallback.
        do {
            let transport = MockBatchTransport()
            let storage = MockBatchStorage()
            let singleJoined = ThreadSafeBox<[String]>([])
            transport.capabilitiesHandler = {
                ServerCapabilitiesPayload(
                    apiVersion: 1,
                    features: .init(inlineExternalJoinReceipt: true, batchExternalJoin: false)
                )
            }
            transport.fallbackSingleHandler = { desc, _ in
                singleJoined.withValue { $0.append(desc.cid.rawValue) }
            }
            let coordinator = BatchExternalJoinCoordinator(
                config: BatchExternalJoinConfig(profile: .standard),
                transport: transport,
                storage: storage,
                scheduler: scheduler
            )
            let report = await coordinator.execute(channels: descriptors, autoSelectTopForeground: false)
            XCTAssertFalse(report.usedBatchMode)
            XCTAssertEqual(report.fallbackReason, .capabilityDisabled)
            XCTAssertEqual(report.batchGroupInfoRequests, 0)
            XCTAssertEqual(report.batchExternalJoinRequests, 0)
            XCTAssertEqual(report.singleExternalJoinFallbackCount, 4)
            XCTAssertEqual(Set(singleJoined.value), Set(descriptors.map(\.cid.rawValue)))
        }

        // Case B: Mid-run HTTP 503 `mls_rollout_disabled` on Batch 2 -> Batch 1 accepted preserved, Batch 2 falls back!
        do {
            let transport = MockBatchTransport()
            let storage = MockBatchStorage()
            let singleJoined = ThreadSafeBox<[String]>([])
            let joinBatchCall = ThreadSafeBox<Int>(0)

            transport.batchExternalJoinHandler = { body in
                let call = joinBatchCall.withValue { $0 += 1; return $0 }
                if call == 2 {
                    throw ClientError(with: ErmisApiError(
                        type: .serviceUnavailable,
                        statusCode: 503,
                        message: "MLS capability is temporarily disabled",
                        reason: "mls_rollout_disabled"
                    ))
                }
                return BatchExternalJoinResponseBody(results: body.items.map { item in
                    let (receipt, cursor) = Self.makeValidInlineReceipt(
                        cid: item.cid,
                        operationId: item.operationId,
                        epoch: item.epoch,
                        commit: Data(item.commit),
                        groupInfo: Data(item.groupInfo)
                    )
                    return BatchExternalJoinItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "accepted",
                        externalJoinReceipt: receipt,
                        acceptanceCursor: cursor
                    )
                })
            }
            transport.fallbackSingleHandler = { desc, _ in
                singleJoined.withValue { $0.append(desc.cid.rawValue) }
            }

            let coordinator = BatchExternalJoinCoordinator(
                config: BatchExternalJoinConfig(profile: .standard, maxItemsPerBatch: 2),
                transport: transport,
                storage: storage,
                scheduler: scheduler
            )
            let report = await coordinator.execute(channels: descriptors, autoSelectTopForeground: false)
            XCTAssertEqual(report.fallbackReason, .rolloutDisabled503)
            XCTAssertEqual(report.outcomesByCid[descriptors[0].cid.rawValue], .accepted)
            XCTAssertEqual(report.outcomesByCid[descriptors[1].cid.rawValue], .accepted)
            XCTAssertEqual(report.outcomesByCid[descriptors[2].cid.rawValue], .fellBackToSingle)
            XCTAssertEqual(report.outcomesByCid[descriptors[3].cid.rawValue], .fellBackToSingle)
            XCTAssertEqual(Set(singleJoined.value), Set([descriptors[2].cid.rawValue, descriptors[3].cid.rawValue]))
        }

        // Case C: HTTP 404 on group_info/batch -> clean fallback to single External Join.
        do {
            let transport = MockBatchTransport()
            let storage = MockBatchStorage()
            let singleJoined = ThreadSafeBox<[String]>([])
            transport.groupInfoBatchHandler = { _ in
                throw ClientError(with: ErmisApiError(type: .apiNotFound, statusCode: 404, message: "Not Found"))
            }
            transport.fallbackSingleHandler = { desc, _ in
                singleJoined.withValue { $0.append(desc.cid.rawValue) }
            }
            let coordinator = BatchExternalJoinCoordinator(
                config: BatchExternalJoinConfig(profile: .standard),
                transport: transport,
                storage: storage,
                scheduler: scheduler
            )
            let report = await coordinator.execute(channels: descriptors, autoSelectTopForeground: false)
            XCTAssertEqual(report.fallbackReason, .endpointUnsupported404Or405)
            XCTAssertEqual(Set(singleJoined.value), Set(descriptors.map(\.cid.rawValue)))
        }
    }

    // MARK: - Test 8: End-to-End Real OpenMLS + Real `E2eRepository` + `#12-audit` + `CP05_5` Telemetry

    private final class LiveE2eBatchMockAPIClient: APIClient {
        let lock = NSLock()
        var peersByCid: [String: OpenMlsPeer] = [:]
        var batchEnabled = true
        var batchGroupInfoCalls = 0
        var batchExternalJoinCalls = 0
        var batchReceiptCalls = 0
        var singleReceiptGetCalls = 0
        var scopeSyncCalls = 0

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            func replyJSON(_ obj: [String: Any]) {
                do {
                    let data = try JSONSerialization.data(withJSONObject: obj)
                    completion(.success(try JSONDecoder.default.decode(Response.self, from: data)))
                } catch {
                    completion(.failure(error))
                }
            }

            switch endpoint.path {
            case .capabilities:
                replyJSON([
                    "api_version": 1,
                    "features": [
                        "inline_external_join_receipt": true,
                        "batch_external_join": batchEnabled
                    ]
                ])

            case .batchGroupInfo:
                guard let body = endpoint.body as? BatchGetGroupInfoRequestBody else {
                    completion(.failure(ClientError.Unexpected("Invalid batch group_info body")))
                    return
                }
                lock.lock(); batchGroupInfoCalls += 1; let peers = peersByCid; lock.unlock()
                var items: [[String: Any]] = []
                for ch in body.channels {
                    if let peer = peers[ch.cid], let gi = try? peer.groupInfoBytes() {
                        items.append([
                            "cid": ch.cid,
                            "status": "ok",
                            "epoch": Int(peer.group.epoch()),
                            "group_generation": 0,
                            "group_info": gi.base64EncodedString(),
                            "group_info_sha256": B08BatchExternalJoinTests.sha256Hex(gi),
                            "is_stale": false,
                            "external_join_prerequisite": ["reason": "active_member_recovery"]
                        ])
                    } else {
                        items.append([
                            "cid": ch.cid,
                            "status": "error",
                            "error_code": "channel_not_found",
                            "retryable": false
                        ])
                    }
                }
                replyJSON([
                    "results": items,
                    "truncated_by_byte_budget": false,
                    "next_offset": NSNull()
                ])

            case .batchExternalJoin:
                guard let body = endpoint.body as? BatchExternalJoinRequestBody else {
                    completion(.failure(ClientError.Unexpected("Invalid batch external_join body")))
                    return
                }
                lock.lock(); batchExternalJoinCalls += 1; let peers = peersByCid; lock.unlock()
                var results: [[String: Any]] = []
                for item in body.items {
                    let commitData = Data(item.commit)
                    let giData = Data(item.groupInfo)
                    if let peer = peers[item.cid] {
                        try? peer.processExternalCommit(commitData)
                    }
                    let eventId = UUID().uuidString.lowercased()
                    let commitSha = B08BatchExternalJoinTests.sha256Hex(commitData)
                    let giSha = B08BatchExternalJoinTests.sha256Hex(giData)
                    results.append([
                        "cid": item.cid,
                        "operation_id": item.operationId,
                        "status": "accepted",
                        "external_join_receipt": [
                            "version": 1,
                            "operation_id": item.operationId,
                            "state": "accepted",
                            "cid": item.cid,
                            "delivery_pending": false,
                            "group_generation": item.groupGeneration,
                            "epoch": item.epoch,
                            "group_id": NSNull(),
                            "event_id": eventId,
                            "commit_sha256": commitSha,
                            "group_info_sha256": giSha,
                            "accepted_at": B08BatchExternalJoinTests.defaultAcceptedAt,
                            "acceptance_context": [
                                "version": 1,
                                "event_id": eventId,
                                "cid": item.cid,
                                "group_generation": item.groupGeneration,
                                "epoch": item.epoch,
                                "accepted_at": B08BatchExternalJoinTests.defaultAcceptedAtSec,
                                "payload_sha256": commitSha,
                                "provenance": "bellboy_transition_v1"
                            ]
                        ],
                        "acceptance_cursor": [
                            "created_at": B08BatchExternalJoinTests.defaultAcceptedAt,
                            "event_id": eventId,
                            "ordering": ExternalJoinAcceptanceCursorPayload.canonicalOrdering,
                            "visibility_model": "snapshot_read_committed_with_overlap",
                            "recommended_overlap_ms": 2_000
                        ]
                    ])
                }
                replyJSON(["results": results])

            case .batchExternalJoinReceipts:
                lock.lock(); batchReceiptCalls += 1; lock.unlock()
                replyJSON(["results": [], "truncated_by_byte_budget": false, "next_offset": NSNull()])

            case .mlsControl(let path) where path.contains("/external_join/operations/"):
                lock.lock(); singleReceiptGetCalls += 1; lock.unlock()
                completion(.failure(ClientError.Unexpected("Should not poll single receipt on happy path")))

            case .e2eSync:
                lock.lock(); scopeSyncCalls += 1; lock.unlock()
                replyJSON(["channels": [:]])

            default:
                completion(.failure(ClientError.Unexpected("Unhandled fixture endpoint \(endpoint.path.value)")))
            }
        }
    }

    func testRealOpenMlsEndToEndBatchExternalJoinPreservesAudit12AndCP05_5Telemetry() async throws {
        let userId = "b08-real-user"
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("b08-e2e-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let suiteName = "b08.e2e." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rootDir)
        }

        let db = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let dbLoaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !db.persistentStoreCoordinator.persistentStores.isEmpty },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dbLoaded], timeout: 5), .completed)

        let secureStore = MemorySecureStore()
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: secureStore)
        let mlsClient = MlsClient(
            storageFolderURL: rootDir,
            deviceIdStore: deviceStore,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try mlsClient.setup(with: userId)
        defer { try? mlsClient.reset() }

        let baseURL = try XCTUnwrap(URL(string: "https://b08-live.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: baseURL, authURL: baseURL, stickerURL: baseURL, apiKey: APIKey("b08-key"))
        let decoder = DefaultRequestDecoder()
        let api = LiveE2eBatchMockAPIClient(
            sessionConfiguration: .ephemeral,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: .ephemeral)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: .ephemeral))
        )

        let parentCid = try Self.makeCid("live-parent", type: .team)
        let topicCid = try Self.makeCid("live-topic", type: .topic)
        let siblingCid = try Self.makeCid("live-sibling", type: .team)

        let parentPeer = try OpenMlsPeer(cid: parentCid.rawValue)
        let topicPeer = try OpenMlsPeer(cid: topicCid.rawValue)
        let siblingPeer = try OpenMlsPeer(cid: siblingCid.rawValue)
        api.peersByCid = [
            parentCid.rawValue: parentPeer,
            topicCid.rawValue: topicPeer,
            siblingCid.rawValue: siblingPeer
        ]

        // Seed Core Data channels (parent + gated topic + sibling).
        let channelRows: [[String: Any]] = [
            [
                "channel": [
                    "cid": parentCid.rawValue,
                    "type": "team",
                    "created_at": "2026-12-01T00:00:00Z",
                    "updated_at": "2026-12-01T00:00:00Z",
                    "mls_enabled": true
                ],
                "membership": [
                    "user_id": userId,
                    "user": ["id": userId, "project_id": Self.testProject],
                    "channel_role": "member",
                    "blocked": false,
                    "banned": false,
                    "created_at": "2026-12-01T00:00:00Z"
                ],
                "messages": [],
                "read": []
            ],
            [
                "channel": [
                    "cid": topicCid.rawValue,
                    "type": "topic",
                    "parent_cid": parentCid.rawValue,
                    "gate": true,
                    "e2ee_group_id": topicCid.rawValue,
                    "created_at": "2026-12-01T00:00:00Z",
                    "updated_at": "2026-12-01T00:00:00Z",
                    "mls_enabled": true
                ],
                "membership": [
                    "user_id": userId,
                    "user": ["id": userId, "project_id": Self.testProject],
                    "channel_role": "member",
                    "blocked": false,
                    "banned": false,
                    "created_at": "2026-12-01T00:00:00Z"
                ],
                "messages": [],
                "read": []
            ],
            [
                "channel": [
                    "cid": siblingCid.rawValue,
                    "type": "team",
                    "created_at": "2026-12-01T00:00:00Z",
                    "updated_at": "2026-12-01T00:00:00Z",
                    "mls_enabled": true
                ],
                "membership": [
                    "user_id": userId,
                    "user": ["id": userId, "project_id": Self.testProject],
                    "channel_role": "member",
                    "blocked": false,
                    "banned": false,
                    "created_at": "2026-12-01T00:00:00Z"
                ],
                "messages": [],
                "read": []
            ]
        ]
        let listPayload = try JSONDecoder.default.decode(
            ChannelListPayload.self,
            from: JSONSerialization.data(withJSONObject: ["channels": channelRows])
        )
        let savedExp = expectation(description: "channels saved")
        db.write({ session in
            _ = session.saveChannelList(payload: listPayload, query: nil)
        }, completion: { err in
            XCTAssertNil(err)
            savedExp.fulfill()
        })
        await fulfillment(of: [savedExp], timeout: 5)

        let eventCenter = EventNotificationCenter(database: db)
        let scheduler = UnifiedSyncScheduler()
        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)

        let repo = E2eRepository(
            database: db,
            eventNotificationCenter: eventCenter,
            mlsClient: mlsClient,
            apiClient: api,
            unifiedSyncScheduler: scheduler
        )
        repo.syncStartupTelemetry = telemetry
        repo.setWebSocketConnectedForAudit(true)

        // Execute real OpenMLS Batch External Join (passing gated topic BEFORE parent to verify ordering!).
        let report = await repo.batchExternalJoinChannels(
            cids: [topicCid, parentCid, siblingCid],
            explicitForegroundCids: [],
            requiresActiveMemberRecovery: false,
            autoSelectTopForeground: false
        )

        XCTAssertTrue(report.usedBatchMode)
        XCTAssertEqual(report.outcomesByCid[parentCid.rawValue], .accepted)
        XCTAssertEqual(report.outcomesByCid[siblingCid.rawValue], .accepted)
        XCTAssertEqual(report.outcomesByCid[topicCid.rawValue], .accepted)
        XCTAssertEqual(api.singleReceiptGetCalls, 0, "0 GET /receipt polling on happy path")
        XCTAssertEqual(api.batchReceiptCalls, 0, "0 receipts/batch calls on happy path")
        XCTAssertEqual(api.scopeSyncCalls, 0, "#12-audit: connected WS + valid acceptance_cursor skips immediate background scope_sync")

        // Verify real OpenMLS groups are active, operational at epoch 1, and can decrypt real peer messages!
        for (cid, peer, expectedText) in [
            (parentCid, parentPeer, "hello-parent-b08"),
            (topicCid, topicPeer, "hello-topic-b08"),
            (siblingCid, siblingPeer, "hello-sibling-b08")
        ] {
            XCTAssertTrue(mlsClient.isGroupLoaded(cid: cid.rawValue))
            let group = try mlsClient.loadGroup(with: cid.rawValue)
            XCTAssertTrue(group.isOperational())
            XCTAssertEqual(group.epoch(), 1)
            // Decrypt a real OpenMLS application message sent by the peer at epoch 1!
            let ciphertext = try peer.encryptMessage(text: expectedText)
            let batchDecrypted = try mlsClient.decryptApplicationBatchDeferred(ciphertexts: [ciphertext], in: group)
            XCTAssertNil(batchDecrypted.failure)
            let decryptedContent = try XCTUnwrap(batchDecrypted.messages.first?.content)
            let decodedPayload = try JSONDecoder().decode(E2ePayload.self, from: decryptedContent)
            XCTAssertEqual(decodedPayload.text, expectedText)

            // #12-audit: `needs_catchup = true` MUST be set for every background-skipped channel!
            XCTAssertTrue(repo.isScopeMarkedNeedsCatchup(cid.rawValue))
        }

        // Verify CP05_5 telemetry recorded `.groupInfo` & `.externalJoin` spans and 0 `.receipt` spans.
        let snap = telemetry.snapshot()
        XCTAssertGreaterThanOrEqual(snap.phaseSummary[StartupPhase.groupInfo.rawValue]?.count ?? 0, 2)
        XCTAssertGreaterThanOrEqual(snap.phaseSummary[StartupPhase.externalJoin.rawValue]?.count ?? 0, 2)
        XCTAssertEqual(snap.phaseSummary[StartupPhase.receipt.rawValue]?.count ?? 0, 0)
    }
}
