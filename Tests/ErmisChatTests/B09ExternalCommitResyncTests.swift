//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import XCTest
import open_mls_ios
@testable import ErmisChat

final class B09ExternalCommitResyncTests: XCTestCase {
    private static let thirtyDaysSeconds: UInt64 = 30 * 24 * 60 * 60 // 2_592_000
    private static let pastSkewMarginSeconds: UInt64 = 60 * 60 // 3_600
    private static let testProject = "11111111-1111-4111-8111-111111111111"
    private static let acceptedAt = "2027-01-02T04:00:00.123456Z"
    private static let acceptedAtSec: UInt64 = 1_798_862_400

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

        init(cid: String, userId: String = "b09-peer-owner") throws {
            self.cid = cid
            self.identity = try Identity(provider: provider, userId: userId)
            self.group = try Group.createWithCid(provider: provider, founder: identity, cid: cid)
            try group.saveState(provider: provider)
        }

        func addMember(keyPackageBytes: Data) throws -> (welcome: Data, ratchetTree: RatchetTree) {
            let kp = try KeyPackage.fromBytes(data: keyPackageBytes)
            let bundle = try group.addMembers(provider: provider, sender: identity, newMembers: [kp])
            try group.mergePendingCommit(provider: provider)
            try group.saveState(provider: provider)
            return (try XCTUnwrap(bundle.welcome), group.exportRatchetTree())
        }

        func advanceEpochs(_ count: Int) throws {
            for _ in 0..<count {
                _ = try group.selfUpdate(provider: provider, sender: identity)
                try group.mergePendingCommit(provider: provider)
                try group.saveState(provider: provider)
            }
        }

        func groupInfoBytes() throws -> Data {
            try group.exportGroupInfo(provider: provider, sender: identity, withRatchetTree: true)
        }

        func groupInfoPayload(
            channel: [String: Any],
            prerequisite: String? = "active_member_recovery"
        ) throws -> [String: Any] {
            let gi = try groupInfoBytes()
            var obj: [String: Any] = [
                "channel": channel,
                "group_info": gi.base64EncodedString(),
                "epoch": group.epoch(),
                "hash": B09ExternalCommitResyncTests.sha256Hex(gi),
                "is_stale": false,
                "group_generation": 0
            ]
            if let prerequisite {
                obj["external_join_prerequisite"] = ["reason": prerequisite]
            }
            return obj
        }

        func processExternalCommit(_ commitData: Data) throws {
            _ = try group.processMessage(provider: provider, msg: commitData)
            try group.saveState(provider: provider)
        }

        func encryptApplicationMessage(text: String) throws -> (ciphertext: Data, epoch: UInt64) {
            let body = try JSONEncoder().encode(E2ePayload(text: text, attachments: [], stickerUrl: nil))
            let cipher = try group.createMessage(provider: provider, sender: identity, plaintext: body)
            try group.saveState(provider: provider)
            return (cipher, group.epoch())
        }

        func decryptFromPeer(_ ciphertext: Data) throws -> E2ePayload {
            let processed = try group.processMessage(provider: provider, msg: ciphertext)
            try group.saveState(provider: provider)
            return try JSONDecoder().decode(E2ePayload.self, from: try XCTUnwrap(processed.content))
        }
    }

    private final class B09FixtureAPI: APIClient {
        enum PostBehavior {
            case inlineAccepted
            case cooldown429(retryAfterSeconds: UInt64?, retryAfterHeader: String?)
            case headConflictRejected
            case lostResponseAcceptOnServer
            case undeliveredOutcomeUnknown
            case serverError500
        }

        let lock = NSLock()
        var roots: [[String: Any]] = []
        var generationEpochByCid: [String: Int] = [:]
        var groupInfoByCid: [String: [String: Any]] = [:]
        var dynamicGroupInfoProvider: ((ChannelId) throws -> [String: Any])?
        var postBehavior: PostBehavior = .inlineAccepted
        var receiptNetworkError: Error?
        var syncHandler: ((E2eSyncRequestBody) throws -> Result<[String: Any], Error>)?
        var onExternalJoinSubmit: ((ChannelId, [String: Any]) throws -> Void)?
        var commitEventIdByCid: [String: String] = [:]

        private(set) var groupInfoRequestCount = 0
        private(set) var externalJoinPostCount = 0
        private(set) var receiptGetCount = 0
        private(set) var submittedPayloads: [[String: Any]] = []
        private(set) var submittedRawBodies: [Data] = []
        private var acceptedByOpId: [String: (cid: String, body: [String: Any], eventId: String)] = [:]
        private var undeliveredByOpId: [String: (cid: String, body: [String: Any], eventId: String)] = [:]
        private var rejectedHeadConflictByOpId: [String: (cid: String, body: [String: Any])] = [:]

        func promoteUndeliveredToAccepted(operationId: String) {
            lock.lock()
            defer { lock.unlock() }
            if let entry = undeliveredByOpId.removeValue(forKey: operationId) {
                acceptedByOpId[operationId] = entry
            }
        }

        func seedUndeliveredOperation(operationId: String, cid: String, body: [String: Any], eventId: String) {
            lock.lock()
            defer { lock.unlock() }
            undeliveredByOpId[operationId] = (cid, body, eventId)
        }

        func seedAcceptedOperation(operationId: String, cid: String, body: [String: Any], eventId: String) {
            lock.lock()
            defer { lock.unlock() }
            undeliveredByOpId.removeValue(forKey: operationId)
            acceptedByOpId[operationId] = (cid, body, eventId)
        }

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            func reply(_ object: [String: Any]) {
                do {
                    let data = try JSONSerialization.data(withJSONObject: object)
                    completion(.success(try JSONDecoder.default.decode(Response.self, from: data)))
                } catch {
                    completion(.failure(error))
                }
            }

            switch endpoint.path {
            case .channels:
                guard let query = endpoint.body as? ChannelListQuery,
                      let encoded = try? JSONEncoder.ermis.encode(query),
                      let body = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
                      let filter = body["filter_conditions"] as? [String: Any] else {
                    completion(.failure(ClientError("Invalid channel query")))
                    return
                }
                let isTopics = filter["type"] as? [String] == ["topic"]
                lock.lock()
                let rows = isTopics ? [] : roots
                lock.unlock()
                reply(["channels": rows])

            case .mlsGeneration(let cid):
                lock.lock()
                let epoch = generationEpochByCid[cid.rawValue] ?? 0
                lock.unlock()
                reply([
                    "group_generation": 0,
                    "current_epoch": epoch,
                    "membership_version": "b09-fixture",
                    "state": "activated",
                    "reason": "delivery_pending",
                    "retryable": false,
                    "incident_id": NSNull(),
                    "recovery_action": "none",
                    "recovery_revision": "1",
                    "repair_retry_until": NSNull(),
                    "capability": [
                        "protocol_version": 1,
                        "automatic_enabled": false,
                        "repair_timeout_seconds": 900,
                        "max_group_info_bytes": 1048576,
                        "max_ratchet_tree_bytes": 1048576,
                        "max_welcome_recipients": 200,
                        "max_welcome_bytes": 6291456
                    ]
                ])

            case .e2eSync:
                guard let body = endpoint.body as? E2eSyncRequestBody else {
                    completion(.failure(ClientError("Invalid sync body")))
                    return
                }
                lock.lock()
                let handler = syncHandler
                lock.unlock()
                if let handler {
                    do {
                        switch try handler(body) {
                        case .success(let obj): reply(obj)
                        case .failure(let err): completion(.failure(err))
                        }
                    } catch {
                        completion(.failure(error))
                    }
                    return
                }
                var channels: [String: Any] = [:]
                for (cid, _) in body.cursors {
                    channels[cid] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                }
                reply(["channels": channels])

            case .getGroupInfo(let cid):
                lock.lock()
                groupInfoRequestCount += 1
                let dynamicProvider = dynamicGroupInfoProvider
                let info = groupInfoByCid[cid.rawValue]
                lock.unlock()
                if let dynamicProvider {
                    do {
                        reply(try dynamicProvider(cid))
                    } catch {
                        completion(.failure(error))
                    }
                } else if let info {
                    reply(info)
                } else {
                    completion(.failure(ClientError("Missing fixture group_info for \(cid.rawValue)")))
                }

            case .externalJoin(let cid):
                do {
                    let bytes = try XCTUnwrap(endpoint.body as? Data)
                    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                    let opId = try XCTUnwrap(object["operation_id"] as? String)
                    lock.lock()
                    externalJoinPostCount += 1
                    submittedPayloads.append(object)
                    submittedRawBodies.append(bytes)
                    let behavior = postBehavior
                    let callback = onExternalJoinSubmit
                    let eventId = commitEventIdByCid[cid.rawValue] ?? UUID().uuidString.lowercased()
                    lock.unlock()

                    switch behavior {
                    case .cooldown429(let retryAfterSeconds, let retryAfterHeader):
                        let apiError = ErmisApiError(
                            type: .serviceUnavailable,
                            statusCode: 429,
                            message: "External commit resync cooldown exceeded; retry later",
                            reason: "resync_cooldown_exceeded",
                            retryAfterHeader: retryAfterHeader,
                            retryAfterSeconds: retryAfterSeconds
                        )
                        completion(.failure(ClientError(with: apiError)))
                        return

                    case .serverError500:
                        let apiError = ErmisApiError(
                            type: .internalServerError,
                            statusCode: 500,
                            message: "internal_server_error"
                        )
                        completion(.failure(ClientError(with: apiError)))
                        return

                    case .headConflictRejected:
                        try callback?(cid, object)
                        lock.lock()
                        rejectedHeadConflictByOpId[opId] = (cid.rawValue, object)
                        lock.unlock()
                        let apiError = ErmisApiError(
                            type: .inputNotCorrect,
                            statusCode: 409,
                            message: "head_conflict",
                            reason: "head_conflict"
                        )
                        completion(.failure(ClientError(with: apiError)))
                        return

                    case .lostResponseAcceptOnServer:
                        try callback?(cid, object)
                        lock.lock()
                        acceptedByOpId[opId] = (cid.rawValue, object, eventId)
                        lock.unlock()
                        completion(.failure(URLError(.timedOut)))
                        return

                    case .undeliveredOutcomeUnknown:
                        try callback?(cid, object)
                        lock.lock()
                        undeliveredByOpId[opId] = (cid.rawValue, object, eventId)
                        lock.unlock()
                        completion(.failure(URLError(.timedOut)))
                        return

                    case .inlineAccepted:
                        try callback?(cid, object)
                        lock.lock()
                        acceptedByOpId[opId] = (cid.rawValue, object, eventId)
                        lock.unlock()
                        let commitData = Data(base64Encoded: (object["commit"] as? String) ?? "") ?? Data()
                        let giData = Data(base64Encoded: (object["group_info"] as? String) ?? "") ?? Data()
                        let commitSha = B09ExternalCommitResyncTests.sha256Hex(commitData)
                        let giSha = B09ExternalCommitResyncTests.sha256Hex(giData)
                        let epoch = object["epoch"] as? Int ?? 1
                        let gen = object["group_generation"] as? Int ?? 0
                        let channelPayload: [String: Any] = [
                            "channel": [
                                "cid": cid.rawValue,
                                "type": cid.type.rawValue,
                                "created_at": "2026-11-19T00:00:00Z",
                                "updated_at": "2026-11-19T00:00:00Z",
                                "mls_enabled": true,
                                "mls_epoch": epoch
                            ],
                            "messages": [],
                            "read": [],
                            "topics": [],
                            "external_join_receipt": [
                                "version": 1,
                                "operation_id": opId,
                                "cid": cid.rawValue,
                                "state": "accepted",
                                "delivery_pending": false,
                                "group_generation": gen,
                                "epoch": epoch,
                                "commit_sha256": commitSha,
                                "group_info_sha256": giSha,
                                "event_id": eventId,
                                "accepted_at": B09ExternalCommitResyncTests.acceptedAt,
                                "acceptance_context": [
                                    "version": 1,
                                    "event_id": eventId,
                                    "cid": cid.rawValue,
                                    "group_generation": gen,
                                    "epoch": epoch,
                                    "accepted_at": B09ExternalCommitResyncTests.acceptedAtSec,
                                    "payload_sha256": commitSha,
                                    "provenance": "bellboy_transition_v1"
                                ]
                            ],
                            "acceptance_cursor": [
                                "created_at": B09ExternalCommitResyncTests.acceptedAt,
                                "event_id": eventId,
                                "ordering": ExternalJoinAcceptanceCursorPayload.canonicalOrdering,
                                "visibility_model": "snapshot_read_committed_with_overlap",
                                "recommended_overlap_ms": 2000
                            ]
                        ]
                        reply(channelPayload)
                    }
                } catch {
                    completion(.failure(error))
                }

            case .mlsControl(let path) where path.contains("/external_join/operations/"):
                let opId = String(path.split(separator: "/").last ?? "")
                lock.lock()
                receiptGetCount += 1
                let err = receiptNetworkError
                let saved = acceptedByOpId[opId]
                let undelivered = undeliveredByOpId[opId]
                let rejected = rejectedHeadConflictByOpId[opId]
                lock.unlock()
                if let err {
                    completion(.failure(err))
                    return
                }
                if let rejected {
                    let commitData = Data(base64Encoded: (rejected.body["commit"] as? String) ?? "") ?? Data()
                    let giData = Data(base64Encoded: (rejected.body["group_info"] as? String) ?? "") ?? Data()
                    reply([
                        "version": 1,
                        "operation_id": opId,
                        "cid": rejected.cid,
                        "state": "rejected",
                        "delivery_pending": false,
                        "group_generation": rejected.body["group_generation"] ?? 0,
                        "epoch": rejected.body["epoch"] ?? 1,
                        "group_id": NSNull(),
                        "commit_sha256": B09ExternalCommitResyncTests.sha256Hex(commitData),
                        "group_info_sha256": B09ExternalCommitResyncTests.sha256Hex(giData),
                        "event_id": NSNull(),
                        "acceptance_context": NSNull(),
                        "rejection_reason": "head_conflict",
                        "rejected_at": B09ExternalCommitResyncTests.acceptedAt
                    ])
                    return
                }
                guard let saved else {
                    if let undelivered {
                        let commitData = Data(base64Encoded: (undelivered.body["commit"] as? String) ?? "") ?? Data()
                        let giData = Data(base64Encoded: (undelivered.body["group_info"] as? String) ?? "") ?? Data()
                        reply([
                            "version": 1,
                            "operation_id": opId,
                            "cid": undelivered.cid,
                            "state": "outcome_unknown",
                            "delivery_pending": false,
                            "group_generation": undelivered.body["group_generation"] ?? 0,
                            "epoch": undelivered.body["epoch"] ?? 1,
                            "group_id": NSNull(),
                            "commit_sha256": B09ExternalCommitResyncTests.sha256Hex(commitData),
                            "group_info_sha256": B09ExternalCommitResyncTests.sha256Hex(giData),
                            "event_id": NSNull(),
                            "acceptance_context": NSNull()
                        ])
                        return
                    }
                    reply([
                        "version": 1,
                        "operation_id": opId,
                        "cid": "",
                        "state": "outcome_unknown"
                    ])
                    return
                }
                let commitData = Data(base64Encoded: (saved.body["commit"] as? String) ?? "") ?? Data()
                let giData = Data(base64Encoded: (saved.body["group_info"] as? String) ?? "") ?? Data()
                let commitSha = B09ExternalCommitResyncTests.sha256Hex(commitData)
                let giSha = B09ExternalCommitResyncTests.sha256Hex(giData)
                let epoch = saved.body["epoch"] as? Int ?? 1
                let gen = saved.body["group_generation"] as? Int ?? 0
                reply([
                    "version": 1,
                    "operation_id": opId,
                    "cid": saved.cid,
                    "state": "accepted",
                    "delivery_pending": false,
                    "group_generation": gen,
                    "epoch": epoch,
                    "commit_sha256": commitSha,
                    "group_info_sha256": giSha,
                    "event_id": saved.eventId,
                    "accepted_at": B09ExternalCommitResyncTests.acceptedAt,
                    "acceptance_context": [
                        "version": 1,
                        "event_id": saved.eventId,
                        "cid": saved.cid,
                        "group_generation": gen,
                        "epoch": epoch,
                        "accepted_at": B09ExternalCommitResyncTests.acceptedAtSec,
                        "payload_sha256": commitSha,
                        "provenance": "bellboy_transition_v1"
                    ]
                ])

            default:
                completion(.failure(ClientError("Unhandled fixture endpoint \(endpoint.path.value)")))
            }
        }
    }

    private struct SessionFixture {
        let root: URL
        let suite: String
        let defaults: UserDefaults
        let devices: MlsDeviceIdStore
        let db: DatabaseContainer
        let api: B09FixtureAPI
        let center: EventNotificationCenter
        let client: MlsClient
        let repo: E2eRepository
        let updater: ChannelListUpdater

        func cleanup() {
            repo.reset()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeFixture(
        userId: String = "b09-ios-user",
        prepare: ((MlsClient) throws -> Void)? = nil
    ) throws -> SessionFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("b09-ios-\(UUID().uuidString)")
        let suite = "b09-ios-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let devices = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MemorySecureStore())
        let client = MlsClient(
            storageFolderURL: root,
            deviceIdStore: devices,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try client.setup(with: userId)
        try prepare?(client)

        let db = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !db.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let now = Date()
        let currentUser = CurrentUserPayload(
            id: userId,
            projectId: Self.testProject,
            name: "B09 Fixture User",
            imageURL: nil,
            phone: nil,
            email: nil,
            role: .user,
            createdAt: now,
            updatedAt: now,
            deactivatedAt: nil,
            lastActiveAt: now,
            isOnline: true,
            isInvisible: false,
            isBanned: false,
            isBlocked: false,
            language: nil,
            isEmailVerified: true,
            bellBoyId: "",
            aboutMe: ""
        )
        try db.writeAndWait { session in
            try session.saveCurrentUser(payload: currentUser, projectId: Self.testProject)
        }

        let base = try XCTUnwrap(URL(string: "https://b09-fixture.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = B09FixtureAPI(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        let center = EventNotificationCenter(database: db)
        let repo = E2eRepository(database: db, eventNotificationCenter: center, mlsClient: client, apiClient: api)
        let updater = ChannelListUpdater(database: db, apiClient: api, e2eRepository: repo)
        return SessionFixture(
            root: root,
            suite: suite,
            defaults: defaults,
            devices: devices,
            db: db,
            api: api,
            center: center,
            client: client,
            repo: repo,
            updater: updater
        )
    }

    private func channelRow(
        _ cid: String,
        userId: String = "b09-ios-user",
        mlsEpoch: Int = 1,
        createdAt: String = "2026-11-19T00:00:00Z"
    ) -> [String: Any] {
        [
            "channel": [
                "cid": cid,
                "type": "team",
                "created_at": createdAt,
                "updated_at": createdAt,
                "mls_enabled": true,
                "mls_epoch": mlsEpoch
            ],
            "membership": [
                "user_id": userId,
                "user": ["id": userId, "project_id": Self.testProject],
                "channel_role": "member",
                "blocked": false,
                "banned": false,
                "created_at": createdAt
            ],
            "messages": [],
            "read": [],
            "topics": []
        ]
    }

    private func decodeChannelPayload(_ row: [String: Any]) throws -> ChannelPayload {
        let data = try JSONSerialization.data(withJSONObject: ["channels": [row]])
        return try XCTUnwrap(JSONDecoder.default.decode(ChannelListPayload.self, from: data).channels.first)
    }

    private func listQuery(userId: String = "b09-ios-user") -> ChannelListQuery {
        var q = ChannelListQuery(filter: .allChannels(memberId: userId, projectId: Self.testProject), pageSize: 10)
        q.shouldLoadAllChannels = true
        q.sessionReadinessProjectId = Self.testProject
        return q
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ initial: Value) { self.value = initial }
        func withValue<T>(_ body: (inout Value) -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            return body(&value)
        }
        var current: Value {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    private func seedStoredMessage(
        id: String,
        cidString: String,
        channel: ChannelDTO,
        text: String,
        encryptedData: Data,
        mlsEpoch: Int64,
        decryptedText: String?,
        createdAt: Date,
        in ctx: NSManagedObjectContext
    ) {
        let msg = MessageDTO.loadOrCreate(id: id, context: ctx, cache: nil)
        msg.cid = cidString
        msg.channel = channel
        msg.type = MessageType.regular.rawValue
        msg.text = text
        msg.encryptedData = encryptedData
        msg.mlsEpoch = mlsEpoch
        msg.createdAt = createdAt.bridgeDate
        msg.updatedAt = createdAt.bridgeDate
        msg.isSilent = false
        msg.mentionedAll = false
        msg.reactionCounts = [:]
        msg.reactionScores = [:]
        if let decryptedText {
            let dec = MessageDecryptDTO.loadOrCreate(messageId: id, context: ctx)
            dec.text = decryptedText
            dec.ciphertextHash = Data(SHA256.hash(data: encryptedData))
            dec.message = msg
            msg.decryptedMessage = dec
        }
    }

    private func makeExternalCommitSyncEvent(
        cidString: String,
        eventId: String,
        createdAt: String,
        epoch: Any,
        commitBase64: String,
        deviceId: String,
        userId: String
    ) -> [String: Any] {
        [
            "event_id": eventId,
            "created_at": createdAt,
            "cid": cidString,
            "type": "protocol",
            "data": [
                "event_id": eventId,
                "created_at": createdAt,
                "type": "external_commit",
                "epoch": epoch,
                "group_generation": 0,
                "commit": commitBase64,
                "device_id": deviceId,
                "user": ["id": userId, "project_id": Self.testProject]
            ]
        ]
    }

    private func awaitCondition(
        timeout: TimeInterval = 8,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping () -> Bool
    ) {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [exp], timeout: timeout), .completed, file: file, line: line)
    }

    // MARK: - 1. Real Promoted XCFramework: isResync / removedOwnLeafIndex, Ghost Hash Eviction, 30d KP Lifetime

    func testPromotedXcframework_ResyncMetadata_FreshVsSameSigner_AndSiblingLeafPreservation() throws {
        let cid = "team:\(Self.testProject):b09-xcframework-resync"
        let peer = try OpenMlsPeer(cid: cid, userId: "alice-owner")

        // Alice device 1 (same signer that will later resync) + Alice device 2 (sibling device that MUST stay alive).
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b09-xcf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "b09-xcf-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let d1Client = MlsClient(
            storageFolderURL: root.appendingPathComponent("d1"),
            deviceIdStore: MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MemorySecureStore()),
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try d1Client.setup(with: "bob-user")
        let d1Welcome = try peer.addMember(keyPackageBytes: XCTUnwrap(d1Client.getKeyPackage()))
        let d1Group = try d1Client.joinWithWelcome(cid: cid, welcome: d1Welcome.welcome, ratchetTree: d1Welcome.ratchetTree)
        let d1OldLeaf = d1Group.ownLeafIndex()

        // Sibling device 2 of the SAME user ("bob-user") with a distinct signer key.
        let d2Provider = Provider()
        let d2Identity = try Identity(provider: d2Provider, userId: "bob-user")
        let d2KpBytes = try d2Identity.keyPackageWithLifetime(provider: d2Provider, lifetimeSecs: nil).toBytes()
        let d2Welcome = try peer.addMember(keyPackageBytes: d2KpBytes)
        let d2Group = try Group.joinWithWelcome(provider: d2Provider, welcome: d2Welcome.welcome, ratchetTree: d2Welcome.ratchetTree)
        let d2Leaf = d2Group.ownLeafIndex()

        // Peer advances epochs while d1 is offline.
        try peer.advanceEpochs(3)
        let gi = try peer.groupInfoBytes()

        // Same-signer resync via MlsClient.externalJoinIsolated -> isResync == true, removedOwnLeafIndex == d1OldLeaf.
        let resyncResult = try d1Client.externalJoinIsolated(cid: cid, generation: 0, groupInfo: gi, expectedGroupId: nil)
        XCTAssertTrue(resyncResult.isResync, "Same-signer external join MUST report isResync == true")
        XCTAssertEqual(resyncResult.removedOwnLeafIndex, d1OldLeaf, "removedOwnLeafIndex MUST match replaced leaf index")

        // Verify checkpoint persists metadata and resumeExternalJoinCandidate restores it!
        var pending = try XCTUnwrap(d1Client.loadPendingGenerationJoin(cid: cid))
        XCTAssertEqual(pending.isResync, true)
        XCTAssertEqual(pending.removedOwnLeafIndex, d1OldLeaf)
        let fakeBody = try JSONEncoder.ermis.encode(
            ExternalJoinRequestBody(
                commit: resyncResult.commit,
                epoch: Int(resyncResult.group.epoch()),
                groupInfo: try d1Client.exportGroupInfo(of: resyncResult.group),
                operationId: UUID().uuidString.lowercased(),
                groupGeneration: 0,
                isResync: resyncResult.isResync
            )
        )
        pending.externalJoinBody = fakeBody
        try d1Client.savePendingGenerationJoin(pending)
        let resumed = try XCTUnwrap(d1Client.resumeExternalJoinCandidate(cid: cid))
        XCTAssertTrue(resumed.isResync)
        XCTAssertEqual(resumed.removedOwnLeafIndex, d1OldLeaf)

        // Peer processes resync external commit -> sibling d2 leaf MUST remain intact!
        try peer.processExternalCommit(resyncResult.commit)
        let bobLeavesAfterResync = peer.group.membersByUserId(userId: "bob-user")
        XCTAssertEqual(bobLeavesAfterResync.count, 2, "Sibling device leaf MUST be preserved alongside d1's new leaf")
        XCTAssertTrue(bobLeavesAfterResync.contains(where: { $0.index == d2Leaf }), "Sibling device leaf index must remain untouched")

        // Fresh external join from a brand-new signer (Carol) -> isResync == false, removedOwnLeafIndex == nil.
        let carolProvider = Provider()
        let carolIdentity = try Identity(provider: carolProvider, userId: "carol-user")
        let giAfterResync = try peer.groupInfoBytes()
        let freshResult = try joinExternalWithPolicy(
            provider: carolProvider,
            identity: carolIdentity,
            groupInfo: giAfterResync,
            ratchetTree: nil,
            allowExpiredTreeLeaves: true
        )
        XCTAssertFalse(freshResult.isResync, "Fresh device external join MUST report isResync == false")
        XCTAssertNil(freshResult.removedOwnLeafIndex, "Fresh device external join MUST NOT remove any own leaf")
        try peer.processExternalCommit(freshResult.commit)
    }

    func testPromotedXcframework_CommitGroupChangesWithSignatureKeyHashes_IdempotentAndNonMutating() throws {
        let cid = "team:\(Self.testProject):b09-ghost-eviction"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b09-evict-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "b09-evict-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let ownerClient = MlsClient(
            storageFolderURL: root,
            deviceIdStore: MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MemorySecureStore()),
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try ownerClient.setup(with: "owner-user")
        let ownerGroup = try ownerClient.createGroup(with: cid)

        // Add ghost device + healthy peer device.
        let ghostProvider = Provider()
        let ghostIdentity = try Identity(provider: ghostProvider, userId: "ghost-user")
        let ghostKp = try ghostIdentity.keyPackageWithLifetime(provider: ghostProvider, lifetimeSecs: nil)
        let ghostHash = Data(SHA256.hash(data: ghostIdentity.signaturePublicKey()))

        let peerProvider = Provider()
        let peerIdentity = try Identity(provider: peerProvider, userId: "healthy-peer")
        let peerKp = try peerIdentity.keyPackageWithLifetime(provider: peerProvider, lifetimeSecs: nil)
        let unknownHash = Data(SHA256.hash(data: Data("absent-signature-key".utf8)))

        let addBundle = try ownerClient.addMember(to: ownerGroup, memberKeyPackages: [ghostKp, peerKp])
        try ownerClient.mergePendingCommit(in: ChannelId(cid: cid))
        let peerGroup = try Group.joinWithWelcome(
            provider: peerProvider,
            welcome: try XCTUnwrap(addBundle.welcome),
            ratchetTree: try ownerClient.loadGroup(with: cid).exportRatchetTree()
        )
        let epochBeforeEvict = try ownerClient.loadGroup(with: cid).epoch()

        // First call: evict ghostHash + report unknownHash as notFound in one commit!
        let first = try ownerClient.commitGroupChangesWithSignatureKeyHashes(
            in: cid,
            removeSignatureKeyHashes: [ghostHash, unknownHash]
        )
        let bundle = try XCTUnwrap(first.commitBundle, "First eviction must produce a commit bundle")
        XCTAssertEqual(first.removedHashes, [ghostHash])
        XCTAssertEqual(first.notFoundHashes, [unknownHash])
        try ownerClient.mergePendingCommit(in: ChannelId(cid: cid))
        let epochAfterEvict = try ownerClient.loadGroup(with: cid).epoch()
        XCTAssertEqual(epochAfterEvict, epochBeforeEvict + 1)

        // Peer converges on the eviction commit!
        _ = try peerGroup.processMessage(provider: peerProvider, msg: bundle.commit)
        XCTAssertEqual(peerGroup.epoch(), epochAfterEvict)
        XCTAssertTrue(peerGroup.membersByUserId(userId: "ghost-user").isEmpty)

        // Second call (idempotent race): ghostHash already absent -> commitBundle == nil, non-mutating!
        let second = try ownerClient.commitGroupChangesWithSignatureKeyHashes(
            in: cid,
            removeSignatureKeyHashes: [ghostHash]
        )
        XCTAssertNil(second.commitBundle, "Idempotent eviction when all hashes absent MUST return commitBundle == nil")
        XCTAssertTrue(second.removedHashes.isEmpty)
        XCTAssertEqual(second.notFoundHashes, [ghostHash])
        XCTAssertEqual(try ownerClient.loadGroup(with: cid).epoch(), epochAfterEvict)
        XCTAssertFalse(try ownerClient.loadGroup(with: cid).hasPendingCommit())
    }

    func testPromotedXcframework_KeyPackage30DayLifetimeDefaultAndCustomOverride() throws {
        XCTAssertEqual(MlsClient.defaultKeyPackageLifetimeSeconds, Self.thirtyDaysSeconds)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b09-kp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "b09-kp-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let client = MlsClient(
            storageFolderURL: root,
            deviceIdStore: MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MemorySecureStore()),
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try client.setup(with: "kp-user")

        let expectedDefaultWindow = Self.thirtyDaysSeconds + Self.pastSkewMarginSeconds

        // 1. MlsClient.createKeyPackageWithLifetime() default 30d + custom override
        let defaultKp = try client.createKeyPackageWithLifetime()
        XCTAssertEqual(defaultKp.lifetimeNotAfter() - defaultKp.lifetimeNotBefore(), expectedDefaultWindow)

        let customLifetime: UInt64 = 86_400
        let customKp = try client.createKeyPackageWithLifetime(lifetimeSecs: customLifetime)
        XCTAssertEqual(customKp.lifetimeNotAfter() - customKp.lifetimeNotBefore(), customLifetime + Self.pastSkewMarginSeconds)

        // 2. getKeyPackage() & generateKeyPackageBatch(count:) default to 30d
        let singleBytes = try XCTUnwrap(client.getKeyPackage())
        let decodedSingle = try KeyPackage.fromBytes(data: singleBytes)
        XCTAssertEqual(decodedSingle.lifetimeNotAfter() - decodedSingle.lifetimeNotBefore(), expectedDefaultWindow)

        let batch = try client.generateKeyPackageBatch(count: 2)
        XCTAssertEqual(batch.count, 2)
        for (kpBytes, _) in batch {
            let kp = try KeyPackage.fromBytes(data: kpBytes)
            XCTAssertEqual(kp.lifetimeNotAfter() - kp.lifetimeNotBefore(), expectedDefaultWindow)
        }

        // 3. prepareKeyPackageUpload(...) defaults to 30d
        let providerId = try client.keyPackageUploadProviderId()
        let uploaded = try client.prepareKeyPackageUpload(
            id: UUID().uuidString.lowercased(),
            scope: "b09-kp-scope",
            nativeProviderId: providerId,
            count: 2
        )
        XCTAssertEqual(uploaded.count, 2)
        for (kpBytes, _) in uploaded {
            let kp = try KeyPackage.fromBytes(data: kpBytes)
            XCTAssertEqual(kp.lifetimeNotAfter() - kp.lifetimeNotBefore(), expectedDefaultWindow)
        }
    }

    // MARK: - 2. Wire DTO Codable Roundtrips & HTTP 429 Decoding

    func testWireDTOs_IsResync_RetryAfterSeconds_And429Decoder() throws {
        // Single ExternalJoinRequestBody: is_resync true / false / omitted
        let singleTrue = ExternalJoinRequestBody(
            commit: Data([1, 2, 3]),
            epoch: 5,
            groupInfo: Data([4, 5, 6]),
            operationId: "00000000-0000-4000-8000-000000000001",
            isResync: true
        )
        let singleTrueJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(singleTrue)) as? [String: Any])
        XCTAssertEqual(singleTrueJSON["is_resync"] as? Bool, true)

        let singleNil = ExternalJoinRequestBody(
            commit: Data([1, 2, 3]),
            epoch: 5,
            groupInfo: Data([4, 5, 6]),
            operationId: "00000000-0000-4000-8000-000000000002"
        )
        let singleNilJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(singleNil)) as? [String: Any])
        XCTAssertNil(singleNilJSON["is_resync"])

        // BatchExternalJoinItemRequest: is_resync true / false
        let batchReq = BatchExternalJoinItemRequest(
            cid: "team:\(Self.testProject):ch1",
            operationId: "00000000-0000-4000-8000-000000000003",
            epoch: 10,
            commit: Data([7, 8]),
            groupInfo: Data([9, 10]),
            isResync: true
        )
        let batchReqJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(batchReq)) as? [String: Any])
        XCTAssertEqual(batchReqJSON["is_resync"] as? Bool, true)

        // BatchExternalJoinItemResult: retry_after_seconds decoding
        let batchItemJSON = Data(#"""
        {
            "cid": "team:11111111-1111-4111-8111-111111111111:ch1",
            "operation_id": "00000000-0000-4000-8000-000000000003",
            "status": "error",
            "error_code": "resync_cooldown_exceeded",
            "retry_after_seconds": 570,
            "message": "External commit resync cooldown exceeded; retry later",
            "retryable": true
        }
        """#.utf8)
        let decodedItem = try JSONDecoder.default.decode(BatchExternalJoinItemResult.self, from: batchItemJSON)
        XCTAssertEqual(decodedItem.status, "error")
        XCTAssertEqual(decodedItem.errorCode, "resync_cooldown_exceeded")
        XCTAssertEqual(decodedItem.retryAfterSeconds, 570)
        XCTAssertEqual(decodedItem.retryable, true)

        // HTTP 429 DefaultRequestDecoder -> ErmisApiError(reason == "resync_cooldown_exceeded", retryAfterSeconds == 570)
        let decoder = DefaultRequestDecoder()
        let body429 = Data(#"""
        {
            "ermis_code": 1,
            "reason": "resync_cooldown_exceeded",
            "message": "External commit resync cooldown exceeded; retry later",
            "retry_after_seconds": 570,
            "retryable": true
        }
        """#.utf8)
        let url = try XCTUnwrap(URL(string: "https://b09-fixture.invalid/v1/e2ee/channels/team/ch1/external_join"))
        let response429 = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "570"]
        ))
        do {
            let _: ChannelPayload = try decoder.decodeRequestResponse(data: body429, response: response429, error: nil)
            XCTFail("Expected HTTP 429 to throw ClientError wrapping ErmisApiError")
        } catch {
            XCTAssertEqual(
                MlsExternalCommitResyncCoordinator.extractCooldownRetryAfterSeconds(from: error),
                570
            )
            let apiErr = (error as? ClientError)?.underlyingError as? ErmisApiError
            XCTAssertEqual(apiErr?.isResyncCooldownExceeded, true)
            XCTAssertEqual(apiErr?.retryAfterSeconds, 570)
            XCTAssertEqual(apiErr?.retryAfterHeader, "570")
        }

        // Header-only Retry-After fallback when JSON omits retry_after_seconds
        let body429NoJsonSecs = Data(#"""
        {
            "ermis_code": 1,
            "reason": "resync_cooldown_exceeded",
            "message": "External commit resync cooldown exceeded; retry later",
            "retryable": true
        }
        """#.utf8)
        let responseHeaderOnly = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 429,
            httpVersion: "HTTP/1.1",
            headerFields: ["Retry-After": "420"]
        ))
        do {
            let _: ChannelPayload = try decoder.decodeRequestResponse(data: body429NoJsonSecs, response: responseHeaderOnly, error: nil)
            XCTFail("Expected HTTP 429 to throw")
        } catch {
            XCTAssertEqual(
                MlsExternalCommitResyncCoordinator.extractCooldownRetryAfterSeconds(from: error),
                420
            )
        }
    }

    // MARK: - 3. replaceRetainedGroup Metadata, 100% Plaintext & Pending Ciphertext Preservation, Zero-PII Telemetry

    func testReplaceRetainedGroup_CapturesResyncMetadata_PreservesPlaintextAndPendingCiphertext_EmitsPrivacySafeTelemetry() throws {
        let userId = "b09-plaintext-user"
        let cidString = "team:\(Self.testProject):b09-plaintext-preserved"
        let cid = try ChannelId(cid: cidString)
        let peer = try OpenMlsPeer(cid: cidString)
        let fmt = ISO8601DateFormatter()
        let t0 = "2026-11-19T12:00:00Z"

        var oldLeafIndex: UInt32 = 0
        let f = try makeFixture(userId: userId, prepare: { client in
            let w = try peer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            let group = try client.joinWithWelcome(cid: cidString, welcome: w.welcome, ratchetTree: w.ratchetTree, expectedEpoch: 1)
            oldLeafIndex = group.ownLeafIndex()
        })
        defer { f.cleanup() }

        // Seed channel + pre-resync decrypted message (epoch 1) + pre-resync pending ciphertext (epoch 10).
        let oldMsgId = "00000000-0000-4000-8000-000000000201"
        let oldMsgPlaintext = "historical-plaintext-must-survive-resync"
        let oldMsgCipher = try peer.encryptApplicationMessage(text: oldMsgPlaintext)
        let pendingPreResyncId = "00000000-0000-4000-8000-000000000202"
        let pendingPreResyncBytes = Data("opaque-pending-ciphertext-epoch-10".utf8)

        let initialPayload = try decodeChannelPayload(channelRow(cidString, userId: userId, mlsEpoch: 1, createdAt: t0))
        try f.db.writeAndWait { session in
            let channel = try session.saveChannel(payload: initialPayload, query: nil, cache: nil)
            channel.mlsGroupJoinedAt = fmt.date(from: t0)?.bridgeDate
            channel.mlsFirstDecryptableEpoch = 1

            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            self.seedStoredMessage(
                id: oldMsgId,
                cidString: cidString,
                channel: channel,
                text: oldMsgPlaintext,
                encryptedData: oldMsgCipher.ciphertext,
                mlsEpoch: 1,
                decryptedText: oldMsgPlaintext,
                createdAt: fmt.date(from: t0) ?? Date(),
                in: ctx
            )
            self.seedStoredMessage(
                id: pendingPreResyncId,
                cidString: cidString,
                channel: channel,
                text: "",
                encryptedData: pendingPreResyncBytes,
                mlsEpoch: 10,
                decryptedText: nil,
                createdAt: (fmt.date(from: t0) ?? Date()).addingTimeInterval(60),
                in: ctx
            )
        }

        // Also seed an already-decrypted E2eeInboxEventDTO row to verify normalization never downgrades it.
        let inbox = E2eeDurableInboxStore(database: f.db)
        let oldAppEventJSON: [String: Any] = [
            "event_id": oldMsgId,
            "created_at": t0,
            "type": "application",
            "data": [
                "id": oldMsgId,
                "cid": cidString,
                "type": "regular",
                "content_type": "mls",
                "text": "",
                "created_at": t0,
                "updated_at": t0,
                "user": ["id": "b09-peer-owner", "project_id": Self.testProject],
                "mls_ciphertext": oldMsgCipher.ciphertext.base64EncodedString(),
                "mls_epoch": 1,
                "group_generation": 0,
                "e2ee_group_id": cidString
            ]
        ]
        let oldAppEnvelope = try JSONDecoder.default.decode(
            E2eSyncEventEnvelope.self,
            from: JSONSerialization.data(withJSONObject: oldAppEventJSON)
        )
        _ = try inbox.persistPage(accountId: userId, scopeCid: cidString, events: [oldAppEnvelope], hasMore: false, nextCursor: nil)
        try inbox.markApplied(accountId: userId, scopeCid: cidString, envelope: oldAppEnvelope)
        try f.db.writeAndWait { session in
            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            if let row = try E2eeInboxEventDTO.load(accountId: userId, scopeCid: cidString, eventId: oldMsgId, context: ctx) {
                row.applicationDisposition = E2eeApplicationDisposition.decrypted.rawValue
            }
        }

        // Capture structured telemetry events.
        var telemetryEvents: [MlsExternalCommitResyncTelemetryEvent] = []
        let telemetryLock = NSLock()
        f.repo.resyncCoordinator.telemetryObserver = { event in
            telemetryLock.lock()
            telemetryEvents.append(event)
            telemetryLock.unlock()
        }

        // Peer advances 20 epochs -> epoch 21 (with history_gap on sync).
        try peer.advanceEpochs(20)
        XCTAssertEqual(peer.group.epoch(), 21)

        let postResyncPendingId = "00000000-0000-4000-8000-000000000203"
        let postResyncPendingText = "epoch-22-pending-ciphertext-redecrypted"

        let row = channelRow(cidString, userId: userId, mlsEpoch: 21, createdAt: t0)
        f.api.roots = [row]
        f.api.generationEpochByCid[cidString] = 21
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(row["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )
        let extCommitEventId = "00000000-0000-4000-8000-000000000209"
        f.api.commitEventIdByCid[cidString] = extCommitEventId
        let postEventsBox = LockedBox<[[String: Any]]>([])
        f.api.syncHandler = { _ in
            let events = postEventsBox.current
            let next: Any = events.isEmpty ? NSNull() : [
                "created_at": Self.acceptedAt,
                "event_id": extCommitEventId
            ]
            return .success([
                "channels": [
                    cidString: ["events": events, "has_more": false, "next_cursor": next]
                ]
            ])
        }
        f.api.postBehavior = .inlineAccepted
        f.api.onExternalJoinSubmit = { [db = f.db, weak client = f.client] _, body in
            let commitBase64 = try XCTUnwrap(body["commit"] as? String)
            let commitData = try XCTUnwrap(Data(base64Encoded: commitBase64))
            try peer.processExternalCommit(commitData)
            let commitEvent = self.makeExternalCommitSyncEvent(
                cidString: cidString,
                eventId: extCommitEventId,
                createdAt: Self.acceptedAt,
                epoch: body["epoch"] ?? peer.group.epoch(),
                commitBase64: commitBase64,
                deviceId: try XCTUnwrap(client?.currentDeviceId),
                userId: userId
            )
            postEventsBox.withValue { $0 = [commitEvent] }
            // Simulate a realtime epoch-22 pending ciphertext arriving in DB BEFORE local activation!
            let encryptedPost = try peer.encryptApplicationMessage(text: postResyncPendingText)
            try db.writeAndWait { session in
                let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
                let ch = try XCTUnwrap(session.channel(cid: cid))
                self.seedStoredMessage(
                    id: postResyncPendingId,
                    cidString: cidString,
                    channel: ch,
                    text: "",
                    encryptedData: encryptedPost.ciphertext,
                    mlsEpoch: Int64(encryptedPost.epoch),
                    decryptedText: nil,
                    createdAt: Date(),
                    in: ctx
                )
            }
        }

        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            (try? f.client.loadGroup(with: cidString).epoch()) == 22 && !f.repo.sessionProgress.hasPendingWork
        }

        // Verify POST /external_join forwarded is_resync == true!
        XCTAssertEqual(f.api.externalJoinPostCount, 1)
        XCTAssertEqual(f.api.submittedPayloads.first?["is_resync"] as? Bool, true)

        // Verify active generation marker retained isResync & removedOwnLeafIndex!
        let activeMarker = try XCTUnwrap(f.client.loadGenerationMarker(cid: cidString))
        XCTAssertEqual(activeMarker.isResync, true)
        XCTAssertEqual(activeMarker.removedOwnLeafIndex, oldLeafIndex)

        // Verify 100% plaintext history & pending ciphertext preservation + epoch-22 auto re-decryption!
        awaitCondition {
            var redecrypted: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                redecrypted = MessageDecryptDTO.load(messageId: postResyncPendingId, context: f.db.backgroundReadOnlyContext)?.text
            }
            return redecrypted == postResyncPendingText
        }

        var preservedOldPlaintext: String?
        var preservedPendingPreBytes: Data?
        var preservedInboxDisposition: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            preservedOldPlaintext = MessageDecryptDTO.load(messageId: oldMsgId, context: f.db.backgroundReadOnlyContext)?.text
            preservedPendingPreBytes = MessageDTO.load(id: pendingPreResyncId, context: f.db.backgroundReadOnlyContext)?.encryptedData
            let req = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
            req.predicate = NSPredicate(format: "accountId == %@ AND scopeCid == %@ AND eventId == %@", userId, cidString, oldMsgId)
            preservedInboxDisposition = (try? f.db.backgroundReadOnlyContext.fetch(req).first)?.applicationDisposition
        }
        XCTAssertEqual(preservedOldPlaintext, oldMsgPlaintext, "Existing decrypted plaintext history MUST be 100% preserved across replaceRetainedGroup")
        XCTAssertEqual(preservedPendingPreBytes, pendingPreResyncBytes, "Existing pending ciphertext bytes MUST NOT be deleted across replaceRetainedGroup")
        XCTAssertEqual(preservedInboxDisposition, E2eeApplicationDisposition.decrypted.rawValue, "Already-decrypted inbox row MUST retain .decrypted disposition")

        // Verify structured telemetry (started + accepted) with exact metadata & zero PII/secrets!
        telemetryLock.lock()
        let captured = telemetryEvents
        telemetryLock.unlock()
        XCTAssertTrue(captured.contains(where: { $0.status == .started && $0.isResync && $0.removedOwnLeafIndex == oldLeafIndex }))
        XCTAssertTrue(captured.contains(where: { $0.status == .accepted && $0.isResync && $0.removedOwnLeafIndex == oldLeafIndex && $0.attemptCount == 0 }))
        let expectedScopeSha = MlsExternalCommitResyncCoordinator.scopeSha256(for: cidString)
        for ev in captured {
            XCTAssertEqual(ev.scopeSha256, expectedScopeSha)
            let encoded = String(data: try JSONEncoder().encode(ev), encoding: .utf8) ?? ""
            XCTAssertFalse(encoded.contains(cidString), "Telemetry must NEVER contain raw cid")
            XCTAssertFalse(encoded.contains(userId), "Telemetry must NEVER contain userId")
            XCTAssertFalse(encoded.contains(oldMsgPlaintext), "Telemetry must NEVER contain plaintext")
        }

        // Verify field marker projector accepts resync telemetry and degraded_needs_user_retry readiness!
        let sampleResyncLog = "mls_external_commit_resync scope_sha256=\(expectedScopeSha) endpoint=single status=degraded_needs_user_retry is_resync=true removed_own_leaf_index=\(oldLeafIndex) attempt_count=3 retry_after_seconds=570"
        XCTAssertEqual(MlsFieldMarkerProjector.project(sampleResyncLog + " secret=leak"), sampleResyncLog)
        let sampleReadinessLog = "[E2EE_JOIN] stage=readiness_changed source=readiness readiness=\(E2eeChannelReadiness.degradedNeedsUserRetry.rawValue)"
        XCTAssertEqual(
            MlsFieldMarkerProjector.project(sampleReadinessLog),
            "join_checkpoint stage=readiness_changed source=readiness readiness=degraded_needs_user_retry"
        )
    }

    // MARK: - 4. Single 429 resync_cooldown_exceeded + Retry Budget Exhaustion (3) -> degraded_needs_user_retry -> User Retry

    func testSingleEndpoint429Cooldown_RespectsRetryAfter_ExhaustsBudgetAt3_AndRecoversOnExplicitUserRetry() throws {
        let userId = "b09-cooldown-user"
        let cidString = "team:\(Self.testProject):b09-single-429"
        let cid = try ChannelId(cid: cidString)
        let peer = try OpenMlsPeer(cid: cidString)

        let f = try makeFixture(userId: userId, prepare: { client in
            let w = try peer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            _ = try client.joinWithWelcome(cid: cidString, welcome: w.welcome, ratchetTree: w.ratchetTree, expectedEpoch: 1)
        })
        defer { f.cleanup() }

        try peer.advanceEpochs(4)
        let row = channelRow(cidString, userId: userId, mlsEpoch: Int(peer.group.epoch()))
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: try decodeChannelPayload(row), query: nil, cache: nil)
        }
        f.api.roots = [row]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(row["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )

        // Make retained group non-operational so replaceRetainedGroup is authorized directly.
        // Instead, use history_gap via initial channel list sync with 429 postBehavior!
        var fakeNow: TimeInterval = 1_800_000_000
        let clockLock = NSLock()
        f.repo.resyncCoordinator.nowEpochSeconds = {
            clockLock.lock(); defer { clockLock.unlock() }
            return fakeNow
        }
        var telemetry: [MlsExternalCommitResyncTelemetryEvent] = []
        f.repo.resyncCoordinator.telemetryObserver = { ev in
            clockLock.lock(); telemetry.append(ev); clockLock.unlock()
        }

        // First trigger a retained replay block via initial update while server rejects POST with 429.
        f.api.postBehavior = .cooldown429(retryAfterSeconds: 120, retryAfterHeader: "120")
        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            f.api.externalJoinPostCount == 1 && !f.repo.sessionProgress.hasPendingWork
        }

        // After Attempt 1 (429 retry_after_seconds=120):
        // - Uncommitted candidate checkpoint MUST be cleanly retired (not stuck pending!)
        // - attemptCount == 1, NOT degraded yet
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cidString), "Uncommitted candidate MUST be retired after 429 resync_cooldown_exceeded")
        XCTAssertEqual(f.api.receiptGetCount, 0, "Definite 429 pre-reservation rejection MUST NOT fall back to GET /receipt")
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 1)
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)

        // Immediate automatic retry BEFORE cooldown expires (+30s) -> blocked locally with 0 HTTP calls!
        clockLock.lock(); fakeNow += 30; clockLock.unlock()
        let blockedByCooldown = expectation(description: "local cooldown blocks hammer")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let cooldownErr = error as? ExternalJoinResyncCooldownError
            XCTAssertNotNil(cooldownErr)
            XCTAssertEqual(cooldownErr?.source, "local_cooldown")
            XCTAssertEqual(cooldownErr?.retryAfterSeconds, 90)
            XCTAssertEqual(cooldownErr?.isDegradedNeedsUserRetry, false)
            blockedByCooldown.fulfill()
        }
        wait(for: [blockedByCooldown], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 1, "Local cooldown MUST NOT send another POST before retry_after_seconds elapses")

        // Advance past cooldown -> Attempt 2 returns 429 -> attemptCount == 2
        clockLock.lock(); fakeNow += 95; clockLock.unlock()
        let attempt2 = expectation(description: "attempt 2 hits 429")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let cooldownErr = error as? ExternalJoinResyncCooldownError
            XCTAssertEqual(cooldownErr?.attemptCount, 2)
            XCTAssertEqual(cooldownErr?.isDegradedNeedsUserRetry, false)
            attempt2.fulfill()
        }
        wait(for: [attempt2], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 2)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 2)

        // Advance past cooldown -> Attempt 3 returns 429 -> attemptCount == 3 -> degraded_needs_user_retry!
        clockLock.lock(); fakeNow += 125; clockLock.unlock()
        let attempt3 = expectation(description: "attempt 3 exhausts budget")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let cooldownErr = error as? ExternalJoinResyncCooldownError
            XCTAssertEqual(cooldownErr?.attemptCount, 3)
            XCTAssertEqual(cooldownErr?.isDegradedNeedsUserRetry, true)
            attempt3.fulfill()
        }
        wait(for: [attempt3], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 3)
        XCTAssertTrue(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(f.repo.readiness(for: cid), .degradedNeedsUserRetry)
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldAutoHealReadiness(.degradedNeedsUserRetry))
        XCTAssertFalse(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.degradedNeedsUserRetry))
        XCTAssertTrue(E2eeSelfHealingPolicy.shouldEscalateManualRetry(.degradedNeedsUserRetry, userInitiatedRetry: true))

        // Even well AFTER cooldown expires (+1000s), automatic background attempts and passive ensureE2eeReady MUST halt (0 HTTP calls)!
        clockLock.lock(); fakeNow += 1_000; clockLock.unlock()
        let postCountBeforeBlocked = f.api.externalJoinPostCount
        let giCountBeforeBlocked = f.api.groupInfoRequestCount

        let attempt4Blocked = expectation(description: "attempt 4 halted by degraded_needs_user_retry")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let exhausted = error as? ExternalJoinResyncBudgetExhaustedError
            XCTAssertNotNil(exhausted)
            XCTAssertEqual(exhausted?.attemptCount, 3)
            XCTAssertEqual(exhausted?.maxAttempts, 3)
            attempt4Blocked.fulfill()
        }
        wait(for: [attempt4Blocked], timeout: 5)

        let passiveEnsure = expectation(description: "passive ensureE2eeReady returns degraded_needs_user_retry")
        f.repo.ensureE2eeReady(for: cid) { state in
            XCTAssertEqual(state, .degradedNeedsUserRetry)
            passiveEnsure.fulfill()
        }
        wait(for: [passiveEnsure], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, postCountBeforeBlocked)
        XCTAssertEqual(f.api.groupInfoRequestCount, giCountBeforeBlocked)

        // Explicit user retry resets budget and succeeds cleanly!
        let extCommitEventId = "00000000-0000-4000-8000-000000000429"
        f.api.commitEventIdByCid[cidString] = extCommitEventId
        let retrySyncEvents = LockedBox<[[String: Any]]>([])
        f.api.syncHandler = { _ in
            let events = retrySyncEvents.current
            let next: Any = events.isEmpty ? NSNull() : [
                "created_at": Self.acceptedAt,
                "event_id": extCommitEventId
            ]
            return .success([
                "channels": [
                    cidString: ["events": events, "has_more": false, "next_cursor": next]
                ]
            ])
        }
        f.api.postBehavior = .inlineAccepted
        f.api.onExternalJoinSubmit = { [weak client = f.client] _, body in
            let commitBase64 = try XCTUnwrap(body["commit"] as? String)
            let commitData = try XCTUnwrap(Data(base64Encoded: commitBase64))
            try peer.processExternalCommit(commitData)
            let commitEvent = self.makeExternalCommitSyncEvent(
                cidString: cidString,
                eventId: extCommitEventId,
                createdAt: Self.acceptedAt,
                epoch: body["epoch"] ?? peer.group.epoch(),
                commitBase64: commitBase64,
                deviceId: try XCTUnwrap(client?.currentDeviceId),
                userId: userId
            )
            retrySyncEvents.withValue { $0 = [commitEvent] }
        }
        let userRetryDone = expectation(description: "explicit user retry succeeds")
        f.repo.retryExternalCommitResync(for: cid) { state in
            XCTAssertEqual(state, .ready)
            userRetryDone.fulfill()
        }
        wait(for: [userRetryDone], timeout: 8)
        XCTAssertEqual(f.api.externalJoinPostCount, 4)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 0)
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), peer.group.epoch())

        clockLock.lock()
        let statuses = telemetry.map(\.status)
        clockLock.unlock()
        XCTAssertTrue(statuses.contains(.cooldownDeferred))
        XCTAssertTrue(statuses.contains(.degradedNeedsUserRetry))
        XCTAssertTrue(statuses.contains(.budgetReset))
        XCTAssertTrue(statuses.contains(.accepted))
    }

    // MARK: - 5. Batch Partial resync_cooldown_exceeded (Siblings Unaffected + Retry Budget)

    private final class MockBatchResyncTransport: BatchExternalJoinTransport, @unchecked Sendable {
        let recordedBatchItems = LockedBox<[BatchExternalJoinItemRequest]>([])
        let receiptBatchCalls = LockedBox<Int>(0)
        let cooldownCids = LockedBox<[String: UInt64]>([:])
        let headConflictCids = LockedBox<Set<String>>([])
        let failNextBatchWithTimeout = LockedBox<Bool>(false)
        let serverAcceptedByOpId = LockedBox<[String: BatchExternalJoinItemRequest]>([:])

        func fetchServerCapabilities() async -> ServerCapabilitiesPayload {
            ServerCapabilitiesPayload(apiVersion: 1, features: .init(inlineExternalJoinReceipt: true, batchExternalJoin: true))
        }

        func fetchGroupInfoBatch(_ body: BatchGetGroupInfoRequestBody) async throws -> BatchGetGroupInfoResponseBody {
            let results = body.channels.map { req -> BatchGroupInfoItemResult in
                let gi = Data("gi:\(req.cid)".utf8)
                return BatchGroupInfoItemResult(
                    cid: req.cid,
                    status: "ok",
                    epoch: 5,
                    groupGeneration: 0,
                    groupId: nil,
                    groupInfo: gi.uint8Array,
                    groupInfoSha256: B09ExternalCommitResyncTests.sha256Hex(gi),
                    isStale: false,
                    externalJoinPrerequisite: ExternalJoinPrerequisitePayload(reason: "active_member_recovery")
                )
            }
            return BatchGetGroupInfoResponseBody(results: results, truncatedByByteBudget: false, nextOffset: nil)
        }

        private func makeRejectedReceipt(for item: BatchExternalJoinItemRequest) throws -> BatchExternalJoinRejectedReceiptPayload {
            let commitSha = B09ExternalCommitResyncTests.sha256Hex(Data(item.commit))
            let giSha = B09ExternalCommitResyncTests.sha256Hex(Data(item.groupInfo))
            let json: [String: Any] = [
                "version": 1,
                "operation_id": item.operationId,
                "cid": item.cid,
                "state": "rejected",
                "delivery_pending": false,
                "group_generation": item.groupGeneration,
                "epoch": item.epoch,
                "group_id": NSNull(),
                "commit_sha256": commitSha,
                "group_info_sha256": giSha,
                "event_id": NSNull(),
                "acceptance_context": NSNull(),
                "rejection_reason": "head_conflict",
                "rejected_at": B09ExternalCommitResyncTests.acceptedAt
            ]
            return try JSONDecoder.default.decode(
                BatchExternalJoinRejectedReceiptPayload.self,
                from: JSONSerialization.data(withJSONObject: json)
            )
        }

        private func makeAcceptedReceipt(
            for item: BatchExternalJoinItemRequest
        ) -> (InlineExternalJoinReceiptPayload, ExternalJoinAcceptanceCursorPayload) {
            let eventId = UUID().uuidString.lowercased()
            let commitSha = B09ExternalCommitResyncTests.sha256Hex(Data(item.commit))
            let giSha = B09ExternalCommitResyncTests.sha256Hex(Data(item.groupInfo))
            let context: E2eeArchiveWire = .object([
                "version": .uint(1),
                "event_id": .string(eventId),
                "cid": .string(item.cid),
                "group_generation": .uint(item.groupGeneration),
                "epoch": .uint(item.epoch),
                "accepted_at": .uint(B09ExternalCommitResyncTests.acceptedAtSec),
                "payload_sha256": .string(commitSha),
                "provenance": .string("bellboy_transition_v1")
            ])
            let receipt = InlineExternalJoinReceiptPayload(
                version: 1,
                operationId: item.operationId,
                cid: item.cid,
                state: "accepted",
                deliveryPending: false,
                groupGeneration: item.groupGeneration,
                epoch: item.epoch,
                groupId: nil,
                commitSha256: commitSha,
                groupInfoSha256: giSha,
                eventId: eventId,
                acceptedAt: B09ExternalCommitResyncTests.acceptedAt,
                acceptanceContext: context
            )
            let cursor = ExternalJoinAcceptanceCursorPayload(
                createdAt: B09ExternalCommitResyncTests.acceptedAt,
                eventId: eventId,
                ordering: ExternalJoinAcceptanceCursorPayload.canonicalOrdering,
                visibilityModel: "snapshot_read_committed_with_overlap",
                recommendedOverlapMs: 2_000
            )
            return (receipt, cursor)
        }

        func submitBatchExternalJoin(_ body: BatchExternalJoinRequestBody) async throws -> BatchExternalJoinResponseBody {
            recordedBatchItems.withValue { $0.append(contentsOf: body.items) }
            let shouldTimeout = failNextBatchWithTimeout.withValue { flag -> Bool in
                let prev = flag
                flag = false
                return prev
            }
            if shouldTimeout {
                serverAcceptedByOpId.withValue { map in
                    for item in body.items {
                        map[item.operationId] = item
                    }
                }
                throw URLError(.timedOut)
            }
            let cooldowns = cooldownCids.current
            let conflicts = headConflictCids.current

            let results = try body.items.map { item -> BatchExternalJoinItemResult in
                if let retrySecs = cooldowns[item.cid] {
                    return BatchExternalJoinItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "error",
                        errorCode: "resync_cooldown_exceeded",
                        retryAfterSeconds: retrySecs,
                        message: "External commit resync cooldown exceeded; retry later",
                        retryable: true
                    )
                }
                if conflicts.contains(item.cid) {
                    return BatchExternalJoinItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "error",
                        rejectedReceipt: try makeRejectedReceipt(for: item),
                        errorCode: "epoch_stale",
                        message: "head_conflict",
                        retryable: true
                    )
                }
                let (receipt, cursor) = makeAcceptedReceipt(for: item)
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

        func fetchExternalJoinReceiptsBatch(_ body: BatchExternalJoinReceiptsRequestBody) async throws -> BatchExternalJoinReceiptsResponseBody {
            receiptBatchCalls.withValue { $0 += 1 }
            let accepted = serverAcceptedByOpId.current
            let results = body.items.map { query -> BatchExternalJoinReceiptItemResult in
                if let item = accepted[query.operationId] {
                    let (receipt, cursor) = makeAcceptedReceipt(for: item)
                    return BatchExternalJoinReceiptItemResult(
                        cid: query.cid,
                        operationId: query.operationId,
                        status: "accepted",
                        deliveryPending: false,
                        externalJoinReceipt: receipt,
                        acceptanceCursor: cursor
                    )
                }
                return BatchExternalJoinReceiptItemResult(
                    cid: query.cid,
                    operationId: query.operationId,
                    status: "not_found",
                    retryable: true
                )
            }
            return BatchExternalJoinReceiptsResponseBody(results: results)
        }

        func reconcileSingleExternalJoinReceipt(candidate: BatchExternalJoinPreparedCandidate) async throws -> BatchExternalJoinSingleReceiptOutcome {
            .outcomeUnknown
        }

        func fallbackSingleExternalJoin(descriptor: BatchExternalJoinChannelDescriptor, isForeground: Bool) async throws {}
    }

    private final class MockBatchResyncStorage: BatchExternalJoinStorageAdapter, @unchecked Sendable {
        let coordinator: MlsExternalCommitResyncCoordinator
        let committedCids = LockedBox<[String]>([])
        let discardedCids = LockedBox<[String]>([])
        let loadedCids = LockedBox<Set<String>>([])

        init(coordinator: MlsExternalCommitResyncCoordinator) {
            self.coordinator = coordinator
        }

        func installedGeneration(for cid: ChannelId) async -> Int { 0 }

        func isGroupAlreadyLoaded(cid: ChannelId) async -> Bool {
            loadedCids.current.contains(cid.rawValue)
        }

        func prepareCandidate(
            descriptor: BatchExternalJoinChannelDescriptor,
            groupInfo: BatchGroupInfoItemResult
        ) async throws -> BatchExternalJoinPreparedCandidate? {
            let opId = UUID().uuidString.lowercased()
            let isResync = descriptor.replaceRetainedGroup
            return BatchExternalJoinPreparedCandidate(
                descriptor: descriptor,
                operationId: opId,
                epoch: (groupInfo.epoch ?? 0) + 1,
                groupGeneration: groupInfo.groupGeneration ?? 0,
                groupId: nil,
                commit: Data("commit:\(descriptor.cid.rawValue):\(opId)".utf8),
                groupInfo: Data(groupInfo.groupInfo ?? []),
                isResync: isResync,
                removedOwnLeafIndex: isResync ? 2 : nil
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
            committedCids.withValue { $0.append(candidate.descriptor.cid.rawValue) }
            loadedCids.withValue { $0.insert(candidate.descriptor.cid.rawValue) }
        }

        func retireRejectedCandidate(candidate: BatchExternalJoinPreparedCandidate) async throws {}

        func discardUncommittedCandidate(candidate: BatchExternalJoinPreparedCandidate) async {
            discardedCids.withValue { $0.append(candidate.descriptor.cid.rawValue) }
        }

        func beginBulkBackgroundJoinTracking(cids: [ChannelId]) async -> (wsConnectedAtStart: Bool, wsDisconnectGenAtStart: UInt64) {
            (true, 0)
        }

        func endBulkBackgroundJoinTracking(cids: [ChannelId]) async {}

        func preflightResync(for cid: ChannelId, isResyncRequested: Bool) async -> MlsExternalCommitResyncPreflight {
            guard isResyncRequested || coordinator.hasActiveRestriction(cid: cid.rawValue) else {
                return .allowed(currentAttempts: 0)
            }
            return coordinator.preflight(cid: cid.rawValue, endpoint: "batch", isLostResponseRecovery: false)
        }

        func acquireResyncSubmissionSlot(
            candidate: BatchExternalJoinPreparedCandidate
        ) async -> MlsExternalCommitResyncSubmissionGate {
            coordinator.acquireSubmissionSlot(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
        }

        func recordResyncStarted(candidate: BatchExternalJoinPreparedCandidate) async {
            coordinator.recordResyncStarted(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
        }

        func recordResyncCooldownExceeded(
            candidate: BatchExternalJoinPreparedCandidate,
            retryAfterSeconds: UInt64
        ) async -> MlsExternalCommitResyncRecordResult {
            coordinator.recordCooldownExceeded(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                retryAfterSeconds: retryAfterSeconds,
                consumeAttempt: false,
                endpoint: "batch"
            )
        }

        func recordResyncAttemptRejected(
            candidate: BatchExternalJoinPreparedCandidate,
            reason: String
        ) async -> MlsExternalCommitResyncRecordResult {
            _ = reason
            return coordinator.recordFailure(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                consumeAttempt: false,
                endpoint: "batch"
            )
        }

        func finalizeFailedResyncSubmission(
            candidate: BatchExternalJoinPreparedCandidate
        ) async -> MlsExternalCommitResyncRecordResult {
            coordinator.recordFailure(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                consumeAttempt: false,
                endpoint: "batch"
            )
        }

        func recordResyncAccepted(candidate: BatchExternalJoinPreparedCandidate) async {
            coordinator.recordSuccess(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
        }

        func recordResyncLostResponseRecovered(candidate: BatchExternalJoinPreparedCandidate) async {
            coordinator.recordLostResponseRecovered(
                cid: candidate.descriptor.cid.rawValue,
                isResync: candidate.isResync,
                removedOwnLeafIndex: candidate.removedOwnLeafIndex,
                endpoint: "batch"
            )
        }
    }

    func testBatchExternalJoin_PartialResyncCooldownExceeded_PreservesSiblings_RespectsRetryAfter_AndDegradesAt3() async throws {
        let cidA = try ChannelId(cid: "team:\(Self.testProject):b09-batch-sibling-a")
        let cidB = try ChannelId(cid: "team:\(Self.testProject):b09-batch-resync-b")
        let cidC = try ChannelId(cid: "team:\(Self.testProject):b09-batch-sibling-c")

        let fakeNow = LockedBox<TimeInterval>(1_800_000_000)
        let resyncCoordinator = MlsExternalCommitResyncCoordinator(nowEpochSeconds: { fakeNow.current })
        let transport = MockBatchResyncTransport()
        transport.cooldownCids.withValue { $0[cidB.rawValue] = 570 }
        let storage = MockBatchResyncStorage(coordinator: resyncCoordinator)
        let scheduler = UnifiedSyncScheduler()
        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard),
            transport: transport,
            storage: storage,
            scheduler: scheduler
        )

        let descriptors = [
            BatchExternalJoinChannelDescriptor(cid: cidA, sortRank: 0, replaceRetainedGroup: false),
            BatchExternalJoinChannelDescriptor(
                cid: cidB,
                sortRank: 1,
                requiresActiveMemberRecovery: true,
                replaceRetainedGroup: true
            ),
            BatchExternalJoinChannelDescriptor(cid: cidC, sortRank: 2, replaceRetainedGroup: false)
        ]

        // Run 1: A & C succeed, B hits per-item resync_cooldown_exceeded (570s).
        let report1 = await coordinator.execute(channels: descriptors, autoSelectTopForeground: false)
        XCTAssertTrue(report1.usedBatchMode)
        XCTAssertEqual(report1.outcomesByCid[cidA.rawValue], .accepted, "Sibling A MUST succeed unaffected")
        XCTAssertEqual(report1.outcomesByCid[cidC.rawValue], .accepted, "Sibling C MUST succeed unaffected")
        XCTAssertEqual(report1.outcomesByCid[cidB.rawValue], .cooldownDeferred(retryAfterSeconds: 570))
        XCTAssertEqual(report1.batchExternalJoinRequests, 1, "Must NOT immediately retry cooldown-deferred item in round 2")
        XCTAssertEqual(transport.receiptBatchCalls.current, 0, "Pre-reservation resync_cooldown_exceeded MUST NOT trigger receipts/batch")
        XCTAssertTrue(storage.discardedCids.current.contains(cidB.rawValue), "Uncommitted candidate for B MUST be discarded")

        // Verify exact wire is_resync hints forwarded in batch request!
        let itemByCid = Dictionary(uniqueKeysWithValues: transport.recordedBatchItems.current.map { ($0.cid, $0) })
        XCTAssertEqual(itemByCid[cidA.rawValue]?.isResync, false)
        XCTAssertEqual(itemByCid[cidB.rawValue]?.isResync, true)
        XCTAssertEqual(itemByCid[cidC.rawValue]?.isResync, false)

        // Run 2 BEFORE cooldown expires (+100s) -> B skipped locally with 0 HTTP calls!
        fakeNow.withValue { $0 += 100 }
        let report2 = await coordinator.execute(channels: [descriptors[1]], autoSelectTopForeground: false)
        XCTAssertEqual(report2.outcomesByCid[cidB.rawValue], .cooldownDeferred(retryAfterSeconds: 470))
        XCTAssertEqual(report2.batchGroupInfoRequests, 0)
        XCTAssertEqual(report2.batchExternalJoinRequests, 0)

        // Run 3 after cooldown expires (+500s -> total +600s) -> Attempt 2 returns 570s
        fakeNow.withValue { $0 += 500 }
        let report3 = await coordinator.execute(channels: [descriptors[1]], autoSelectTopForeground: false)
        XCTAssertEqual(report3.outcomesByCid[cidB.rawValue], .cooldownDeferred(retryAfterSeconds: 570))
        XCTAssertEqual(resyncCoordinator.state(for: cidB.rawValue).attemptCount, 2)

        // Run 4 after cooldown expires -> Attempt 3 exhausts budget -> degraded_needs_user_retry!
        fakeNow.withValue { $0 += 600 }
        let report4 = await coordinator.execute(channels: [descriptors[1]], autoSelectTopForeground: false)
        XCTAssertEqual(report4.outcomesByCid[cidB.rawValue], .degradedNeedsUserRetry(attemptCount: 3))
        XCTAssertTrue(resyncCoordinator.isDegradedNeedsUserRetry(cid: cidB.rawValue))

        // Run 5 well after cooldown expires -> STILL blocked with 0 HTTP calls until user retry!
        fakeNow.withValue { $0 += 2_000 }
        let report5 = await coordinator.execute(channels: [descriptors[1]], autoSelectTopForeground: false)
        XCTAssertEqual(report5.outcomesByCid[cidB.rawValue], .degradedNeedsUserRetry(attemptCount: 3))
        XCTAssertEqual(report5.batchGroupInfoRequests, 0)
        XCTAssertEqual(report5.batchExternalJoinRequests, 0)
    }

    // MARK: - 6. Lost-Response Recovery via B06 Canonical Receipt (0 Duplicate Resync, 0 Budget Burn)

    func testLostResponseResyncRecovery_ReconcilesCanonicalReceipt_ZeroDuplicatePost_ZeroBudgetBurn() throws {
        let userId = "b09-lost-response-user"
        let cidString = "team:\(Self.testProject):b09-lost-response"
        let cid = try ChannelId(cid: cidString)
        let peer = try OpenMlsPeer(cid: cidString)
        let t0 = "2026-11-19T12:00:00Z"

        var oldLeafIndex: UInt32 = 0
        let f = try makeFixture(userId: userId, prepare: { client in
            let w = try peer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            let group = try client.joinWithWelcome(cid: cidString, welcome: w.welcome, ratchetTree: w.ratchetTree, expectedEpoch: 1)
            oldLeafIndex = group.ownLeafIndex()
        })
        defer { f.cleanup() }

        // Pre-seed plaintext history to prove lost-response recovery preserves it too.
        let historyMsgId = "00000000-0000-4000-8000-000000000301"
        let historyText = "must-survive-lost-response-recovery"
        let initialRow = channelRow(cidString, userId: userId, mlsEpoch: 1, createdAt: t0)
        try f.db.writeAndWait { session in
            let channel = try session.saveChannel(payload: try decodeChannelPayload(initialRow), query: nil, cache: nil)
            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            self.seedStoredMessage(
                id: historyMsgId,
                cidString: cidString,
                channel: channel,
                text: historyText,
                encryptedData: Data("hist-cipher".utf8),
                mlsEpoch: 1,
                decryptedText: historyText,
                createdAt: Date(),
                in: ctx
            )
        }

        try peer.advanceEpochs(5)
        let row = channelRow(cidString, userId: userId, mlsEpoch: Int(peer.group.epoch()), createdAt: t0)
        f.api.roots = [row]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(row["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )

        var telemetry: [MlsExternalCommitResyncTelemetryEvent] = []
        let tLock = NSLock()
        f.repo.resyncCoordinator.telemetryObserver = { ev in
            tLock.lock(); telemetry.append(ev); tLock.unlock()
        }

        // Attempt 1: Server ACCEPTS POST /external_join, but client suffers lost response (timeout)
        // AND fallback GET /receipt ALSO fails transiently (simulating crash/offline before settlement).
        f.api.postBehavior = .lostResponseAcceptOnServer
        f.api.receiptNetworkError = URLError(.notConnectedToInternet)
        f.api.onExternalJoinSubmit = { _, body in
            let commitData = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            try peer.processExternalCommit(commitData)
        }

        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            f.api.externalJoinPostCount == 1 && f.api.receiptGetCount == 1 && !f.repo.sessionProgress.hasPendingWork
        }

        // Candidate checkpoint MUST remain durable with isResync & removedOwnLeafIndex.
        // The initial dispatched HTTP POST consumed 1 submission slot (1 POST = 1 attempt).
        let persisted = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: cidString))
        XCTAssertNotNil(persisted.externalJoinBody)
        XCTAssertEqual(persisted.isResync, true)
        XCTAssertEqual(persisted.removedOwnLeafIndex, oldLeafIndex)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 1, "Initial dispatched HTTP POST counts as 1 attempt")
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)

        // Receipt-only lookup failure MUST remain 100% free (0 extra POSTs, 0 extra attempts consumed).
        let offlineReceiptRetry = expectation(description: "offline receipt-only lookup consumes 0 attempts")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNotNil(error)
            offlineReceiptRetry.fulfill()
        }
        wait(for: [offlineReceiptRetry], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 1, "Offline receipt lookup MUST NOT dispatch a POST")
        XCTAssertEqual(f.api.receiptGetCount, 2)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 1, "Receipt-only lookup error MUST consume 0 additional attempts")

        // Attempt 2: Network returns -> canonical GET /receipt settles candidate with 0 duplicate POSTs!
        f.api.receiptNetworkError = nil
        let recovered = expectation(description: "lost-response canonical receipt recovery succeeds")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNil(error, "Lost-response recovery should succeed cleanly: \(String(describing: error))")
            recovered.fulfill()
        }
        wait(for: [recovered], timeout: 8)

        XCTAssertEqual(f.api.externalJoinPostCount, 1, "Lost-response recovery MUST NOT submit a duplicate POST /external_join")
        XCTAssertEqual(f.api.receiptGetCount, 3, "Lost-response recovery MUST reconcile via pre-send GET /receipt")
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cidString))
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), peer.group.epoch())
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 0, "Recovery MUST reset retry budget")

        // Verify plaintext preserved & lost_response_recovered telemetry emitted with preserved metadata!
        var preservedText: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            preservedText = MessageDecryptDTO.load(messageId: historyMsgId, context: f.db.backgroundReadOnlyContext)?.text
        }
        XCTAssertEqual(preservedText, historyText)

        tLock.lock()
        let captured = telemetry
        tLock.unlock()
        XCTAssertTrue(
            captured.contains(where: {
                $0.status == .lostResponseRecovered && $0.isResync && $0.removedOwnLeafIndex == oldLeafIndex && $0.attemptCount == 0
            }),
            "Expected lost_response_recovered telemetry with preserved isResync & removedOwnLeafIndex; got \(captured)"
        )
    }

    // MARK: - 7. B09-PARITY-06: Single Head-Conflict Retries Strictly Bounded to 3 Distinct POSTs

    func testSinglePath_ThreeConsecutiveHeadConflicts_StopsAtExact3Posts_Degrades_AndReceiptLookupRemainsFree() throws {
        let userId = "b09-hc-single-user"
        let cidString = "team:\(Self.testProject):b09-hc-single"
        let cid = try ChannelId(cid: cidString)
        let peer = try OpenMlsPeer(cid: cidString)
        let t0 = "2026-11-19T12:00:00Z"

        let f = try makeFixture(userId: userId, prepare: { client in
            let w = try peer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            _ = try client.joinWithWelcome(cid: cidString, welcome: w.welcome, ratchetTree: w.ratchetTree, expectedEpoch: 1)
        })
        defer { f.cleanup() }

        try peer.advanceEpochs(3)
        let initialRow = channelRow(cidString, userId: userId, mlsEpoch: Int(peer.group.epoch()), createdAt: t0)
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: try decodeChannelPayload(initialRow), query: nil, cache: nil)
        }
        f.api.roots = [initialRow]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.dynamicGroupInfoProvider = { _ in
            try peer.groupInfoPayload(
                channel: XCTUnwrap(initialRow["channel"] as? [String: Any]),
                prerequisite: "active_member_recovery"
            )
        }

        // Every POST /external_join triggers a concurrent peer advance + canonical head_conflict rejection!
        f.api.postBehavior = .headConflictRejected
        f.api.onExternalJoinSubmit = { _, _ in
            try peer.advanceEpochs(1)
        }

        // Run initial bootstrap so retained replay block is established and Call 1 executes:
        // Attempt 1 (op1) -> head_conflict (attemptCount=1) -> automatic refresh Attempt 2 (op2) -> head_conflict (attemptCount=2).
        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            f.api.externalJoinPostCount == 2 && !f.repo.sessionProgress.hasPendingWork
        }

        let opIdsAfterCall1 = Set(f.api.submittedPayloads.compactMap { $0["operation_id"] as? String })
        XCTAssertEqual(f.api.externalJoinPostCount, 2, "Call 1 must execute initial attempt + 1 head_conflict refresh")
        XCTAssertEqual(opIdsAfterCall1.count, 2, "Each head_conflict retry must use a distinct operation_id")
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 2, "Both distinct head_conflict operations MUST be counted once each")
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)

        // Call 2: Attempt 3 (op3) -> head_conflict -> attemptCount=3 -> .degradedNeedsUserRetry -> NO 4th refresh POST!
        let call2 = expectation(description: "3rd head_conflict exhausts resync budget without 4th POST")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let exhausted = error as? ExternalJoinResyncBudgetExhaustedError
            XCTAssertNotNil(exhausted, "3rd head_conflict MUST immediately surface ExternalJoinResyncBudgetExhaustedError, got: \(String(describing: error))")
            XCTAssertEqual(exhausted?.attemptCount, 3)
            XCTAssertEqual(exhausted?.maxAttempts, 3)
            call2.fulfill()
        }
        wait(for: [call2], timeout: 8)

        let opIdsAfterCall2 = Set(f.api.submittedPayloads.compactMap { $0["operation_id"] as? String })
        XCTAssertEqual(f.api.externalJoinPostCount, 3, "Strictly at most 3 distinct resync POSTs allowed; no 4th head_conflict refresh")
        XCTAssertEqual(opIdsAfterCall2.count, 3)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 3)
        XCTAssertTrue(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(f.repo.readiness(for: cid), .degradedNeedsUserRetry)

        // Call 3 (automatic): blocked at preflight -> 0 extra GI, 0 extra POST!
        let giBeforeCall3 = f.api.groupInfoRequestCount
        let call3 = expectation(description: "4th automatic call blocked by budget exhaustion")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertTrue(error is ExternalJoinResyncBudgetExhaustedError)
            call3.fulfill()
        }
        wait(for: [call3], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 3)
        XCTAssertEqual(f.api.groupInfoRequestCount, giBeforeCall3)

        // Verify lost-response receipt lookup consumes 0 attempts after explicit reset!
        XCTAssertTrue(f.repo.resetExternalCommitResyncBudget(for: cid))
        f.api.postBehavior = .lostResponseAcceptOnServer
        f.api.receiptNetworkError = URLError(.notConnectedToInternet)
        f.api.onExternalJoinSubmit = { _, body in
            let commitData = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            try peer.processExternalCommit(commitData)
        }
        let lostSubmit = expectation(description: "lost response after reset")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNotNil(error)
            lostSubmit.fulfill()
        }
        wait(for: [lostSubmit], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 4)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 1, "The dispatched POST #4 counts as 1 attempt")

        // Verify a failing receipt lookup consumes 0 additional attempts.
        let failedReceiptCheck = expectation(description: "receipt lookup failure consumes 0 attempts")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNotNil(error)
            failedReceiptCheck.fulfill()
        }
        wait(for: [failedReceiptCheck], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 4)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 1, "Receipt-only lookup MUST consume 0 additional attempts")

        f.api.receiptNetworkError = nil
        let recovered = expectation(description: "receipt lookup recovers cleanly with 0 attempts consumed")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNil(error)
            recovered.fulfill()
        }
        wait(for: [recovered], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 4, "Receipt reconciliation MUST NOT submit a duplicate POST")
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 0)
    }

    // MARK: - 8. B09-PARITY-06: Batch Head-Conflict Retries Strictly Bounded to 3 Distinct POSTs (Siblings Unaffected)

    func testBatchPath_ThreeConsecutiveHeadConflicts_StopsAtExact3Posts_Degrades_SiblingsUnaffected_AndLostResponseReceiptFree() async throws {
        let cidA = try ChannelId(cid: "team:\(Self.testProject):b09-hc-batch-sibling-a")
        let cidB = try ChannelId(cid: "team:\(Self.testProject):b09-hc-batch-resync-b")
        let cidC = try ChannelId(cid: "team:\(Self.testProject):b09-hc-batch-sibling-c")
        let cidD = try ChannelId(cid: "team:\(Self.testProject):b09-hc-batch-lost-d")

        let resyncCoordinator = MlsExternalCommitResyncCoordinator()
        let transport = MockBatchResyncTransport()
        transport.headConflictCids.withValue { $0.insert(cidB.rawValue) }
        let storage = MockBatchResyncStorage(coordinator: resyncCoordinator)
        let scheduler = UnifiedSyncScheduler()
        // Explicitly allow 3 retry rounds (rounds 0..3 = 4 possible rounds!) to prove resync
        // budget caps B strictly at 3 distinct submissions instead of running a 4th in round 3.
        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard, maxRetryRounds: 3),
            transport: transport,
            storage: storage,
            scheduler: scheduler
        )

        let descriptors = [
            BatchExternalJoinChannelDescriptor(cid: cidA, sortRank: 0, replaceRetainedGroup: false),
            BatchExternalJoinChannelDescriptor(
                cid: cidB,
                sortRank: 1,
                requiresActiveMemberRecovery: true,
                replaceRetainedGroup: true
            ),
            BatchExternalJoinChannelDescriptor(cid: cidC, sortRank: 2, replaceRetainedGroup: false)
        ]

        let report = await coordinator.execute(channels: descriptors, autoSelectTopForeground: false)
        XCTAssertTrue(report.usedBatchMode)
        XCTAssertEqual(report.outcomesByCid[cidA.rawValue], .accepted, "Sibling A MUST succeed unaffected")
        XCTAssertEqual(report.outcomesByCid[cidC.rawValue], .accepted, "Sibling C MUST succeed unaffected")
        XCTAssertEqual(report.outcomesByCid[cidB.rawValue], .degradedNeedsUserRetry(attemptCount: 3))

        let bItems = transport.recordedBatchItems.current.filter { $0.cid == cidB.rawValue }
        let distinctBOpIds = Set(bItems.map(\.operationId))
        XCTAssertEqual(bItems.count, 3, "Batch resync MUST execute EXACTLY 3 distinct POST submissions on head_conflict, never 4")
        XCTAssertEqual(distinctBOpIds.count, 3)
        XCTAssertEqual(resyncCoordinator.state(for: cidB.rawValue).attemptCount, 3)
        XCTAssertTrue(resyncCoordinator.isDegradedNeedsUserRetry(cid: cidB.rawValue))

        // Follow-up batch execution for B -> 0 GI, 0 POST!
        let reportFollowup = await coordinator.execute(channels: [descriptors[1]], autoSelectTopForeground: false)
        XCTAssertEqual(reportFollowup.outcomesByCid[cidB.rawValue], .degradedNeedsUserRetry(attemptCount: 3))
        XCTAssertEqual(reportFollowup.batchGroupInfoRequests, 0)
        XCTAssertEqual(reportFollowup.batchExternalJoinRequests, 0)

        // Verify batch lost-response receipt reconciliation consumes 0 attempts!
        transport.failNextBatchWithTimeout.withValue { $0 = true }
        let descD = BatchExternalJoinChannelDescriptor(
            cid: cidD,
            sortRank: 0,
            requiresActiveMemberRecovery: true,
            replaceRetainedGroup: true
        )
        let lostReport = await coordinator.execute(channels: [descD], autoSelectTopForeground: false)
        XCTAssertEqual(lostReport.outcomesByCid[cidD.rawValue], .accepted)
        XCTAssertEqual(lostReport.batchReceiptRequests, 1)
        XCTAssertEqual(resyncCoordinator.state(for: cidD.rawValue).attemptCount, 0, "Batch lost-response receipt reconciliation MUST consume 0 attempts")
        let dItems = transport.recordedBatchItems.current.filter { $0.cid == cidD.rawValue }
        XCTAssertEqual(dItems.count, 1, "Batch lost-response recovery MUST NOT submit a 2nd POST")
    }

    // MARK: - 9. Manual Retry Cooldown Parity Alignment (Blocks Fresh POST Before Retry-After, Keeps Receipt Free)

    func testManualRetryCooldownParity_BlocksFreshPostBeforeRetryAfter_KeepsReceiptFree_AndProceedsAfterExpiry() throws {
        let userId = "b09-manual-cooldown-user"
        let cidString = "team:\(Self.testProject):b09-manual-cooldown"
        let cid = try ChannelId(cid: cidString)
        let peer = try OpenMlsPeer(cid: cidString)
        let receiptCidString = "team:\(Self.testProject):b09-manual-cooldown-receipt"
        let receiptCid = try ChannelId(cid: receiptCidString)
        let receiptPeer = try OpenMlsPeer(cid: receiptCidString)
        let t0 = "2026-11-19T12:00:00Z"

        let f = try makeFixture(userId: userId, prepare: { client in
            let w = try peer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            _ = try client.joinWithWelcome(cid: cidString, welcome: w.welcome, ratchetTree: w.ratchetTree, expectedEpoch: 1)
            let rw = try receiptPeer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            _ = try client.joinWithWelcome(cid: receiptCidString, welcome: rw.welcome, ratchetTree: rw.ratchetTree, expectedEpoch: 1)
        })
        defer { f.cleanup() }

        try peer.advanceEpochs(4)
        let row = channelRow(cidString, userId: userId, mlsEpoch: Int(peer.group.epoch()), createdAt: t0)
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: try decodeChannelPayload(row), query: nil, cache: nil)
        }
        f.api.roots = [row]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(row["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )

        let fakeNow = LockedBox<TimeInterval>(1_800_000_000)
        f.repo.resyncCoordinator.nowEpochSeconds = { fakeNow.current }

        // Exhaust all 3 attempts with 429 resync_cooldown_exceeded (retry_after_seconds = 120).
        f.api.postBehavior = .cooldown429(retryAfterSeconds: 120, retryAfterHeader: "120")
        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            f.api.externalJoinPostCount == 1 && !f.repo.sessionProgress.hasPendingWork
        }

        for expectedAttempt in 2...3 {
            fakeNow.withValue { $0 += 125 }
            let exp = expectation(description: "429 attempt \(expectedAttempt)")
            f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
                XCTAssertEqual((error as? ExternalJoinResyncCooldownError)?.attemptCount, expectedAttempt)
                exp.fulfill()
            }
            wait(for: [exp], timeout: 5)
        }
        XCTAssertEqual(f.api.externalJoinPostCount, 3)
        XCTAssertTrue(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(f.repo.readiness(for: cid), .degradedNeedsUserRetry)

        // BEFORE Retry-After expires (+30s out of 120s -> 90s remaining):
        // Explicit manual retry MUST respect server Retry-After, keep degraded state, and send 0 fresh POSTs!
        fakeNow.withValue { $0 += 30 }
        let giCountBeforeManual = f.api.groupInfoRequestCount
        let postCountBeforeManual = f.api.externalJoinPostCount

        let manualBeforeExpiry = expectation(description: "manual retry blocked while server cooldown active")
        f.repo.retryExternalCommitResync(for: cid) { state in
            XCTAssertEqual(state, .degradedNeedsUserRetry)
            manualBeforeExpiry.fulfill()
        }
        wait(for: [manualBeforeExpiry], timeout: 5)

        let ensureUserBeforeExpiry = expectation(description: "ensureE2eeReady(userInitiatedRetry: true) blocked during cooldown")
        f.repo.ensureE2eeReady(for: cid, userInitiatedRetry: true) { state in
            XCTAssertEqual(state, .degradedNeedsUserRetry)
            ensureUserBeforeExpiry.fulfill()
        }
        wait(for: [ensureUserBeforeExpiry], timeout: 5)

        XCTAssertFalse(
            f.repo.resetExternalCommitResyncBudget(for: cid),
            "Default resetExternalCommitResyncBudget(clearCooldown: false) MUST NOT clear active server Retry-After cooldown"
        )
        XCTAssertEqual(f.api.groupInfoRequestCount, giCountBeforeManual, "Manual retry during active cooldown MUST issue 0 GI requests")
        XCTAssertEqual(f.api.externalJoinPostCount, postCountBeforeManual, "Manual retry during active cooldown MUST issue 0 fresh Resync POSTs")
        XCTAssertTrue(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(f.repo.resyncCoordinator.remainingCooldownSeconds(for: cidString), 90)

        // Verify receipt-only recovery remains FREE even while server Retry-After cooldown is active!
        try receiptPeer.advanceEpochs(2)
        let receiptRow = channelRow(receiptCidString, userId: userId, mlsEpoch: Int(receiptPeer.group.epoch()), createdAt: t0)
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: try decodeChannelPayload(receiptRow), query: nil, cache: nil)
        }
        f.api.groupInfoByCid[receiptCidString] = try receiptPeer.groupInfoPayload(
            channel: XCTUnwrap(receiptRow["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )
        f.api.roots = [row, receiptRow]
        f.api.generationEpochByCid[receiptCidString] = Int(receiptPeer.group.epoch())

        let receiptExtCommitEventId = "00000000-0000-4000-8000-000000000902"
        f.api.commitEventIdByCid[receiptCidString] = receiptExtCommitEventId
        let receiptSyncEvents = LockedBox<[[String: Any]]>([])
        f.api.syncHandler = { body in
            var channels: [String: Any] = [:]
            for (scope, _) in body.cursors {
                if scope == receiptCidString {
                    let evs = receiptSyncEvents.current
                    let next: Any = evs.isEmpty ? NSNull() : ["created_at": Self.acceptedAt, "event_id": receiptExtCommitEventId]
                    channels[scope] = ["events": evs, "has_more": false, "next_cursor": next]
                } else {
                    channels[scope] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                }
            }
            return .success(["channels": channels])
        }
        // Stage a lost-response resync on receiptCid, then impose an active server cooldown on receiptCid!
        f.api.postBehavior = .lostResponseAcceptOnServer
        f.api.receiptNetworkError = URLError(.notConnectedToInternet)
        f.api.onExternalJoinSubmit = { [weak client = f.client] targetCid, body in
            guard targetCid == receiptCid else { return }
            let commitB64 = try XCTUnwrap(body["commit"] as? String)
            try receiptPeer.processExternalCommit(XCTUnwrap(Data(base64Encoded: commitB64)))
            let ev = self.makeExternalCommitSyncEvent(
                cidString: receiptCidString,
                eventId: receiptExtCommitEventId,
                createdAt: Self.acceptedAt,
                epoch: body["epoch"] ?? receiptPeer.group.epoch(),
                commitBase64: commitB64,
                deviceId: try XCTUnwrap(client?.currentDeviceId),
                userId: userId
            )
            receiptSyncEvents.withValue { $0 = [ev] }
        }
        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            f.client.loadPendingGenerationJoin(cid: receiptCidString)?.externalJoinBody != nil
                && !f.repo.sessionProgress.hasPendingWork
        }
        // Impose an active cooldown on receiptCid (simulating degraded+cooldown while a receipt is still pending).
        _ = f.repo.resyncCoordinator.recordCooldownExceeded(
            cid: receiptCidString,
            isResync: true,
            removedOwnLeafIndex: nil,
            retryAfterSeconds: 300,
            endpoint: "single"
        )
        let postsBeforeReceiptRetry = f.api.externalJoinPostCount
        f.api.receiptNetworkError = nil
        let receiptRecovered = expectation(description: "receipt-only recovery stays free during active cooldown")
        f.repo.retryExternalCommitResync(for: receiptCid) { state in
            XCTAssertEqual(state, .ready)
            receiptRecovered.fulfill()
        }
        wait(for: [receiptRecovered], timeout: 8)
        XCTAssertEqual(f.api.externalJoinPostCount, postsBeforeReceiptRetry, "Receipt-only recovery during cooldown MUST issue 0 fresh POSTs")

        // AFTER Retry-After expires on original degraded cid (+95s -> total +125s > 120s):
        // Explicit manual retry resets budget, clears degraded state, and succeeds cleanly!
        fakeNow.withValue { $0 += 95 }
        let extCommitEventId = "00000000-0000-4000-8000-000000000901"
        f.api.commitEventIdByCid[cidString] = extCommitEventId
        let finalSyncEvents = LockedBox<[[String: Any]]>([])
        f.api.syncHandler = { _ in
            let evs = finalSyncEvents.current
            let next: Any = evs.isEmpty ? NSNull() : ["created_at": Self.acceptedAt, "event_id": extCommitEventId]
            return .success(["channels": [cidString: ["events": evs, "has_more": false, "next_cursor": next]]])
        }
        f.api.postBehavior = .inlineAccepted
        f.api.onExternalJoinSubmit = { [weak client = f.client] _, body in
            let commitB64 = try XCTUnwrap(body["commit"] as? String)
            try peer.processExternalCommit(XCTUnwrap(Data(base64Encoded: commitB64)))
            let ev = self.makeExternalCommitSyncEvent(
                cidString: cidString,
                eventId: extCommitEventId,
                createdAt: Self.acceptedAt,
                epoch: body["epoch"] ?? peer.group.epoch(),
                commitBase64: commitB64,
                deviceId: try XCTUnwrap(client?.currentDeviceId),
                userId: userId
            )
            finalSyncEvents.withValue { $0 = [ev] }
        }

        let manualAfterExpiry = expectation(description: "manual retry succeeds after Retry-After expires")
        f.repo.retryExternalCommitResync(for: cid) { state in
            XCTAssertEqual(state, .ready)
            manualAfterExpiry.fulfill()
        }
        wait(for: [manualAfterExpiry], timeout: 8)
        XCTAssertEqual(f.api.externalJoinPostCount, postsBeforeReceiptRetry + 1)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 0)
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), peer.group.epoch())
    }

    // MARK: - 10. B09-PARITY-10: Resumed `outcome_unknown` POSTs Strictly Bounded to 3, Stable Bytes & Free Accepted Recovery

    func testResumedOutcomeUnknownPosts_BoundedTo3_IdenticalOperationIdAndBytes_PreservesCheckpoint_AndRecoversViaFreeReceipt() throws {
        let userId = "b09-parity10-outcome-unknown-user"
        let cidString = "team:\(Self.testProject):b09-parity10-outcome-unknown"
        let cid = try ChannelId(cid: cidString)
        let peer = try OpenMlsPeer(cid: cidString)
        let t0 = "2026-11-19T12:00:00Z"

        var oldLeafIndex: UInt32 = 0
        let f = try makeFixture(userId: userId, prepare: { client in
            let w = try peer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            let group = try client.joinWithWelcome(cid: cidString, welcome: w.welcome, ratchetTree: w.ratchetTree, expectedEpoch: 1)
            oldLeafIndex = group.ownLeafIndex()
        })
        defer { f.cleanup() }

        // Seed plaintext history to ensure it remains intact through degraded state & eventual receipt recovery.
        let historyMsgId = "00000000-0000-4000-8000-000000000910"
        let historyText = "must-survive-outcome-unknown-budget-cap"
        let initialRow = channelRow(cidString, userId: userId, mlsEpoch: 1, createdAt: t0)
        try f.db.writeAndWait { session in
            let channel = try session.saveChannel(payload: try decodeChannelPayload(initialRow), query: nil, cache: nil)
            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            self.seedStoredMessage(
                id: historyMsgId,
                cidString: cidString,
                channel: channel,
                text: historyText,
                encryptedData: Data("hist-cipher-p10".utf8),
                mlsEpoch: 1,
                decryptedText: historyText,
                createdAt: Date(),
                in: ctx
            )
        }

        try peer.advanceEpochs(5)
        let row = channelRow(cidString, userId: userId, mlsEpoch: Int(peer.group.epoch()), createdAt: t0)
        f.api.roots = [row]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(row["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )

        let extCommitEventId = "00000000-0000-4000-8000-000000000911"
        f.api.commitEventIdByCid[cidString] = extCommitEventId
        let syncEvents = LockedBox<[[String: Any]]>([])
        f.api.syncHandler = { _ in
            let evs = syncEvents.current
            let next: Any = evs.isEmpty ? NSNull() : ["created_at": Self.acceptedAt, "event_id": extCommitEventId]
            return .success(["channels": [cidString: ["events": evs, "has_more": false, "next_cursor": next]]])
        }

        var telemetry: [MlsExternalCommitResyncTelemetryEvent] = []
        let tLock = NSLock()
        f.repo.resyncCoordinator.telemetryObserver = { ev in
            tLock.lock(); telemetry.append(ev); tLock.unlock()
        }

        // Every POST times out undelivered & GET /external_join/operations/{id} returns canonical `outcome_unknown`.
        f.api.postBehavior = .undeliveredOutcomeUnknown

        // Recovery #1 (automatic bootstrap/retained recovery -> fresh POST #1).
        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            f.api.externalJoinPostCount == 1 && f.api.receiptGetCount == 1 && !f.repo.sessionProgress.hasPendingWork
        }

        let checkpointAfter1 = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: cidString))
        let frozenBodyBytes = try XCTUnwrap(checkpointAfter1.externalJoinBody)
        let firstOpId = try XCTUnwrap(f.api.submittedPayloads.first?["operation_id"] as? String)
        XCTAssertEqual(checkpointAfter1.isResync, true)
        XCTAssertEqual(checkpointAfter1.removedOwnLeafIndex, oldLeafIndex)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 1)
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)

        // Recovery #2 (automatic -> pre-send GET /receipt `outcome_unknown` -> resumed POST #2 with same op_id & bytes).
        let recovery2 = expectation(description: "resumed recovery #2 dispatches POST #2")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNotNil(error)
            recovery2.fulfill()
        }
        wait(for: [recovery2], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 2)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 2)
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(f.client.loadPendingGenerationJoin(cid: cidString)?.externalJoinBody, frozenBodyBytes)

        // Recovery #3 (automatic -> pre-send GET /receipt `outcome_unknown` -> resumed POST #3 -> budget exhausted -> degraded).
        let recovery3 = expectation(description: "resumed recovery #3 dispatches POST #3 and degrades")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNotNil(error)
            recovery3.fulfill()
        }
        wait(for: [recovery3], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 3)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 3)
        XCTAssertTrue(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(f.repo.readiness(for: cid), .degradedNeedsUserRetry)
        XCTAssertEqual(
            f.client.loadPendingGenerationJoin(cid: cidString)?.externalJoinBody,
            frozenBodyBytes,
            "Persisted candidate checkpoint MUST be preserved while degraded"
        )

        // Recovery #4 (automatic -> pre-send GET /receipt `outcome_unknown` -> BLOCKED at gate, 0 extra POSTs!).
        let recovery4 = expectation(description: "4th automatic recovery MUST NOT dispatch a 4th POST")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let exhausted = error as? ExternalJoinResyncBudgetExhaustedError
            XCTAssertNotNil(exhausted, "Expected ExternalJoinResyncBudgetExhaustedError on 4th automatic recovery, got: \(String(describing: error))")
            XCTAssertEqual(exhausted?.attemptCount, 3)
            XCTAssertEqual(exhausted?.maxAttempts, 3)
            recovery4.fulfill()
        }
        wait(for: [recovery4], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 3, "Automatic recovery MUST stop at at most 3 POST submissions")
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 3)
        XCTAssertEqual(f.repo.readiness(for: cid), .degradedNeedsUserRetry)
        XCTAssertEqual(
            f.client.loadPendingGenerationJoin(cid: cidString)?.externalJoinBody,
            frozenBodyBytes,
            "Persisted candidate checkpoint MUST stay preserved after blocked 4th recovery"
        )

        // Recovery #5 (automatic ensureE2eeReady(userInitiatedRetry: false) while still `outcome_unknown` -> STILL 0 extra POSTs!).
        let receiptsBefore5 = f.api.receiptGetCount
        let recovery5 = expectation(description: "automatic ensureE2eeReady while degraded stays degraded with 0 extra POSTs")
        f.repo.ensureE2eeReady(for: cid, userInitiatedRetry: false) { state in
            XCTAssertEqual(state, .degradedNeedsUserRetry)
            recovery5.fulfill()
        }
        wait(for: [recovery5], timeout: 8)
        XCTAssertGreaterThan(f.api.receiptGetCount, receiptsBefore5, "Recovery #5 should still check free GET /receipt")
        XCTAssertEqual(f.api.externalJoinPostCount, 3, "Automatic recovery while degraded MUST dispatch 0 extra POSTs")
        XCTAssertEqual(f.repo.readiness(for: cid), .degradedNeedsUserRetry)
        XCTAssertEqual(f.client.loadPendingGenerationJoin(cid: cidString)?.externalJoinBody, frozenBodyBytes)

        // Verify ALL 3 POST submissions carried identical operation_id and byte-for-byte identical request body!
        XCTAssertEqual(f.api.submittedPayloads.count, 3)
        XCTAssertEqual(f.api.submittedRawBodies.count, 3)
        let observedOpIds = Set(f.api.submittedPayloads.compactMap { $0["operation_id"] as? String })
        XCTAssertEqual(observedOpIds, [firstOpId], "All resumed submissions MUST preserve identical operation_id")
        XCTAssertEqual(Set(f.api.submittedRawBodies), [frozenBodyBytes], "All resumed submissions MUST send exact same request bytes")
        for payload in f.api.submittedPayloads {
            XCTAssertEqual(payload["is_resync"] as? Bool, true)
        }

        // Verify receipt-only lookup error while degraded stays free (0 POSTs, checkpoint preserved).
        f.api.receiptNetworkError = URLError(.notConnectedToInternet)
        let offlineCheck = expectation(description: "offline receipt lookup while degraded preserves checkpoint")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            XCTAssertNotNil(error)
            offlineCheck.fulfill()
        }
        wait(for: [offlineCheck], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 3)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 3)
        XCTAssertEqual(f.client.loadPendingGenerationJoin(cid: cidString)?.externalJoinBody, frozenBodyBytes)

        // Now server reveals canonical `accepted` receipt for that exact operation_id!
        // Automatic recovery MUST settle cleanly with 0 extra POSTs, clear checkpoint, reset budget, and reach .ready!
        let firstBody = try XCTUnwrap(f.api.submittedPayloads.first)
        let commitB64 = try XCTUnwrap(firstBody["commit"] as? String)
        try peer.processExternalCommit(XCTUnwrap(Data(base64Encoded: commitB64)))
        let extCommitEvent = makeExternalCommitSyncEvent(
            cidString: cidString,
            eventId: extCommitEventId,
            createdAt: Self.acceptedAt,
            epoch: firstBody["epoch"] ?? peer.group.epoch(),
            commitBase64: commitB64,
            deviceId: try XCTUnwrap(f.client.currentDeviceId),
            userId: userId
        )
        syncEvents.withValue { $0 = [extCommitEvent] }
        f.api.receiptNetworkError = nil
        f.api.promoteUndeliveredToAccepted(operationId: firstOpId)

        let receiptsBeforeAccepted = f.api.receiptGetCount
        let recoveredViaReceipt = expectation(description: "automatic receipt-only recovery succeeds with 0 extra POSTs")
        f.repo.ensureE2eeReady(for: cid, userInitiatedRetry: false) { state in
            XCTAssertEqual(state, .ready)
            recoveredViaReceipt.fulfill()
        }
        wait(for: [recoveredViaReceipt], timeout: 8)
        XCTAssertGreaterThan(f.api.receiptGetCount, receiptsBeforeAccepted)

        XCTAssertEqual(f.api.externalJoinPostCount, 3, "Canonical accepted receipt recovery MUST issue 0 extra POSTs")
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cidString), "Checkpoint MUST clear after canonical accepted activation")
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 0)
        XCTAssertFalse(f.repo.resyncState(for: cid).isDegradedNeedsUserRetry)
        XCTAssertEqual(f.repo.readiness(for: cid), .ready)
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), peer.group.epoch())

        var preservedText: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            preservedText = MessageDecryptDTO.load(messageId: historyMsgId, context: f.db.backgroundReadOnlyContext)?.text
        }
        XCTAssertEqual(preservedText, historyText)

        tLock.lock()
        let captured = telemetry
        tLock.unlock()
        XCTAssertTrue(
            captured.contains(where: { $0.status == .degradedNeedsUserRetry && $0.attemptCount == 3 }),
            "Expected degraded_needs_user_retry telemetry after 3 undelivered POSTs; got \(captured)"
        )
        XCTAssertTrue(
            captured.contains(where: {
                $0.status == .lostResponseRecovered && $0.isResync && $0.removedOwnLeafIndex == oldLeafIndex && $0.attemptCount == 0
            }),
            "Expected lost_response_recovered telemetry after canonical accepted receipt recovery; got \(captured)"
        )
    }

    // MARK: - 11. B09-PARITY-15: Single Replay Cooldown Preserves Prepared Receipt & Pending Marker

    func testSingleReplayCooldown_PreservesReceiptAndPendingMarker_BlocksDuringCooldown_AndRecoversViaFreeAcceptedReceipt() throws {
        let userId = "b09-parity15-single-replay-user"
        let cidString = "team:\(Self.testProject):b09-parity15-single-replay"
        let cid = try ChannelId(cid: cidString)
        let peer = try OpenMlsPeer(cid: cidString)
        let t0 = "2026-11-19T12:00:00Z"

        var oldLeafIndex: UInt32 = 0
        let f = try makeFixture(userId: userId, prepare: { client in
            let w = try peer.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            let group = try client.joinWithWelcome(cid: cidString, welcome: w.welcome, ratchetTree: w.ratchetTree, expectedEpoch: 1)
            oldLeafIndex = group.ownLeafIndex()
        })
        defer { f.cleanup() }

        let inboxStore = E2eeDurableInboxStore(database: f.db)
        let fakeNow = LockedBox<TimeInterval>(1_800_000_000)
        f.repo.resyncCoordinator.nowEpochSeconds = { fakeNow.current }

        // Seed BOTH historical plaintext AND pending undecrypted ciphertext.
        let historyMsgId = "00000000-0000-4000-8000-000000000915"
        let historyText = "single-replay-cooldown-history-plaintext"
        let pendingMsgId = "00000000-0000-4000-8000-000000000916"
        let pendingCipherBytes = Data("pending-undecrypted-ciphertext-single-p15".utf8)
        let initialRow = channelRow(cidString, userId: userId, mlsEpoch: 1, createdAt: t0)
        try f.db.writeAndWait { session in
            let channel = try session.saveChannel(payload: try decodeChannelPayload(initialRow), query: nil, cache: nil)
            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            self.seedStoredMessage(
                id: historyMsgId,
                cidString: cidString,
                channel: channel,
                text: historyText,
                encryptedData: Data("hist-cipher-single-p15".utf8),
                mlsEpoch: 1,
                decryptedText: historyText,
                createdAt: Date(timeIntervalSince1970: 1_798_000_000),
                in: ctx
            )
            self.seedStoredMessage(
                id: pendingMsgId,
                cidString: cidString,
                channel: channel,
                text: "",
                encryptedData: pendingCipherBytes,
                mlsEpoch: 7,
                decryptedText: nil,
                createdAt: Date(timeIntervalSince1970: 1_798_000_100),
                in: ctx
            )
        }

        try peer.advanceEpochs(5)
        let row = channelRow(cidString, userId: userId, mlsEpoch: Int(peer.group.epoch()), createdAt: t0)
        f.api.roots = [row]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(row["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )

        let extCommitEventId = "00000000-0000-4000-8000-000000000917"
        f.api.commitEventIdByCid[cidString] = extCommitEventId
        let syncEvents = LockedBox<[[String: Any]]>([])
        f.api.syncHandler = { _ in
            let evs = syncEvents.current
            let next: Any = evs.isEmpty ? NSNull() : ["created_at": Self.acceptedAt, "event_id": extCommitEventId]
            return .success(["channels": [cidString: ["events": evs, "has_more": false, "next_cursor": next]]])
        }

        // Step 1: Ambiguous original fresh POST -> unresolved `outcome_unknown` receipt.
        f.api.postBehavior = .undeliveredOutcomeUnknown
        f.updater.update(channelListQuery: listQuery(userId: userId), userId: userId)
        awaitCondition {
            f.api.externalJoinPostCount == 1 && f.api.receiptGetCount == 1 && !f.repo.sessionProgress.hasPendingWork
        }

        let initialMarker = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: cidString))
        let frozenBodyBytes = try XCTUnwrap(initialMarker.externalJoinBody)
        let initialProof = try XCTUnwrap(try inboxStore.localJoinReceiptProof(accountId: userId, scopeCid: cidString))
        let opId = try XCTUnwrap(f.api.submittedPayloads.first?["operation_id"] as? String)
        XCTAssertEqual(initialProof.status, .prepared)
        XCTAssertEqual(initialMarker.isResync, true)
        XCTAssertEqual(initialMarker.removedOwnLeafIndex, oldLeafIndex)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 1)

        // Step 2: Replay (`!isFreshSubmission`) after `outcome_unknown` receives HTTP 429 `resync_cooldown_exceeded`.
        // MUST preserve BOTH the prepared local receipt AND pending generation marker untouched!
        f.api.postBehavior = .cooldown429(retryAfterSeconds: 180, retryAfterHeader: "180")
        let replayCooldownExp = expectation(description: "single replay receives 429 cooldown")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let cooldown = error as? ExternalJoinResyncCooldownError
            XCTAssertNotNil(cooldown, "Expected ExternalJoinResyncCooldownError, got: \(String(describing: error))")
            XCTAssertEqual(cooldown?.retryAfterSeconds, 180)
            XCTAssertEqual(cooldown?.attemptCount, 2)
            XCTAssertEqual(cooldown?.source, "server_429")
            replayCooldownExp.fulfill()
        }
        wait(for: [replayCooldownExp], timeout: 5)

        XCTAssertEqual(f.api.externalJoinPostCount, 2)
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 2)
        XCTAssertEqual(f.repo.resyncCoordinator.remainingCooldownSeconds(for: cidString), 180)
        // Crucial B09-PARITY-15 invariants: prepared receipt + pending marker MUST survive intact!
        let markerAfter429 = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: cidString))
        XCTAssertEqual(markerAfter429, initialMarker, "Pending generation marker MUST survive replay 429 cooldown")
        XCTAssertEqual(markerAfter429.externalJoinBody, frozenBodyBytes)
        let proofAfter429 = try XCTUnwrap(try inboxStore.localJoinReceiptProof(accountId: userId, scopeCid: cidString))
        XCTAssertEqual(proofAfter429, initialProof, "Prepared local join receipt MUST survive replay 429 cooldown")

        // Step 3: While cooldown is active (+30s -> 150s remaining) and receipt is still `outcome_unknown`,
        // automatic recovery MUST issue 0 extra POSTs and preserve both records.
        fakeNow.withValue { $0 += 30 }
        let blockedDuringCooldown = expectation(description: "automatic recovery blocked with 0 POSTs during cooldown")
        f.repo.externalJoinChannel(cid: cid, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
            let cooldown = error as? ExternalJoinResyncCooldownError
            XCTAssertNotNil(cooldown)
            XCTAssertEqual(cooldown?.retryAfterSeconds, 150)
            XCTAssertEqual(cooldown?.source, "local_cooldown")
            blockedDuringCooldown.fulfill()
        }
        wait(for: [blockedDuringCooldown], timeout: 5)
        XCTAssertEqual(f.api.externalJoinPostCount, 2, "0 POSTs allowed while cooldown is active")
        XCTAssertEqual(f.client.loadPendingGenerationJoin(cid: cidString), initialMarker)
        XCTAssertEqual(try inboxStore.localJoinReceiptProof(accountId: userId, scopeCid: cidString), initialProof)

        // Step 4: Delayed canonical `accepted` receipt arrives while cooldown is STILL active!
        // Original candidate MUST install once via receipt-only settlement with 0 extra POSTs
        // and intact plaintext + pending ciphertext!
        let firstBody = try XCTUnwrap(f.api.submittedPayloads.first)
        let commitB64 = try XCTUnwrap(firstBody["commit"] as? String)
        try peer.processExternalCommit(XCTUnwrap(Data(base64Encoded: commitB64)))
        let postResyncMsgId = "00000000-0000-4000-8000-000000000918"
        let postResyncText = "post-resync-single-p15-msg"
        let postResyncCipher = try peer.encryptApplicationMessage(text: postResyncText)
        try f.db.writeAndWait { session in
            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            let ch = try XCTUnwrap(session.channel(cid: cid))
            self.seedStoredMessage(
                id: postResyncMsgId,
                cidString: cidString,
                channel: ch,
                text: "",
                encryptedData: postResyncCipher.ciphertext,
                mlsEpoch: Int64(postResyncCipher.epoch),
                decryptedText: nil,
                createdAt: Date(),
                in: ctx
            )
        }
        let extCommitEvent = makeExternalCommitSyncEvent(
            cidString: cidString,
            eventId: extCommitEventId,
            createdAt: Self.acceptedAt,
            epoch: firstBody["epoch"] ?? peer.group.epoch(),
            commitBase64: commitB64,
            deviceId: try XCTUnwrap(f.client.currentDeviceId),
            userId: userId
        )
        syncEvents.withValue { $0 = [extCommitEvent] }
        f.api.promoteUndeliveredToAccepted(operationId: opId)

        let receiptsBeforeAccepted = f.api.receiptGetCount
        let recoveredExp = expectation(description: "delayed canonical accepted receipt settles with 0 extra POSTs")
        f.repo.ensureE2eeReady(for: cid, userInitiatedRetry: false) { state in
            XCTAssertEqual(state, .ready)
            recoveredExp.fulfill()
        }
        wait(for: [recoveredExp], timeout: 8)

        XCTAssertGreaterThan(f.api.receiptGetCount, receiptsBeforeAccepted)
        XCTAssertEqual(f.api.externalJoinPostCount, 2, "Receipt-only settlement MUST issue 0 extra POSTs")
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cidString))
        XCTAssertEqual(f.repo.resyncState(for: cid).attemptCount, 0)
        XCTAssertNil(f.repo.resyncCoordinator.remainingCooldownSeconds(for: cidString))
        XCTAssertEqual(f.repo.readiness(for: cid), .ready)
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), peer.group.epoch())

        // Verify post-resync pending ciphertext auto-decrypts AND both historical plaintext & pending ciphertext survived intact!
        awaitCondition {
            var decrypted: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                f.db.backgroundReadOnlyContext.refreshAllObjects()
                decrypted = MessageDecryptDTO.load(messageId: postResyncMsgId, context: f.db.backgroundReadOnlyContext)?.text
            }
            return decrypted == postResyncText
        }

        var preservedHistoryText: String?
        var preservedPendingCipher: Data?
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            preservedHistoryText = MessageDecryptDTO.load(messageId: historyMsgId, context: f.db.backgroundReadOnlyContext)?.text
            preservedPendingCipher = MessageDTO.load(id: pendingMsgId, context: f.db.backgroundReadOnlyContext)?.encryptedData
        }
        XCTAssertEqual(preservedHistoryText, historyText)
        XCTAssertEqual(preservedPendingCipher, pendingCipherBytes)
    }

    // MARK: - 12. B09-PARITY-15: Batch Replay Cooldown Preserves Receipt & Pending Marker, Settles Siblings, Recovers via Free Receipt

    private final class LiveBatchReplayCooldownTransport: BatchExternalJoinTransport, @unchecked Sendable {
        let groupInfoByCid: [String: (bytes: Data, epoch: UInt64, prerequisite: String?)]
        let siblingACid: String
        let resyncBCid: String
        let siblingCCid: String
        let onAccept: (String, BatchExternalJoinItemRequest) throws -> Void

        let batchPostCalls = LockedBox<Int>(0)
        let batchGiCalls = LockedBox<Int>(0)
        let receiptBatchCalls = LockedBox<Int>(0)
        let recordedItems = LockedBox<[BatchExternalJoinItemRequest]>([])
        let initialItemByCid = LockedBox<[String: BatchExternalJoinItemRequest]>([:])
        let acceptedSiblingAByOpId = LockedBox<[String: BatchExternalJoinItemRequest]>([:])

        init(
            groupInfoByCid: [String: (bytes: Data, epoch: UInt64, prerequisite: String?)],
            siblingACid: String,
            resyncBCid: String,
            siblingCCid: String,
            onAccept: @escaping (String, BatchExternalJoinItemRequest) throws -> Void
        ) {
            self.groupInfoByCid = groupInfoByCid
            self.siblingACid = siblingACid
            self.resyncBCid = resyncBCid
            self.siblingCCid = siblingCCid
            self.onAccept = onAccept
        }

        func fetchServerCapabilities() async -> ServerCapabilitiesPayload {
            ServerCapabilitiesPayload(apiVersion: 1, features: .init(inlineExternalJoinReceipt: true, batchExternalJoin: true))
        }

        func fetchGroupInfoBatch(_ body: BatchGetGroupInfoRequestBody) async throws -> BatchGetGroupInfoResponseBody {
            batchGiCalls.withValue { $0 += 1 }
            let results = body.channels.compactMap { req -> BatchGroupInfoItemResult? in
                guard let info = groupInfoByCid[req.cid] else { return nil }
                return BatchGroupInfoItemResult(
                    cid: req.cid,
                    status: "ok",
                    epoch: info.epoch,
                    groupGeneration: 0,
                    groupId: nil,
                    groupInfo: info.bytes.uint8Array,
                    groupInfoSha256: B09ExternalCommitResyncTests.sha256Hex(info.bytes),
                    isStale: false,
                    externalJoinPrerequisite: info.prerequisite.map { ExternalJoinPrerequisitePayload(reason: $0) }
                )
            }
            return BatchGetGroupInfoResponseBody(results: results, truncatedByByteBudget: false, nextOffset: nil)
        }

        private func makeAcceptedReceipt(
            for item: BatchExternalJoinItemRequest
        ) -> (InlineExternalJoinReceiptPayload, ExternalJoinAcceptanceCursorPayload) {
            let eventId = UUID().uuidString.lowercased()
            let commitSha = B09ExternalCommitResyncTests.sha256Hex(Data(item.commit))
            let giSha = B09ExternalCommitResyncTests.sha256Hex(Data(item.groupInfo))
            let context: E2eeArchiveWire = .object([
                "version": .uint(1),
                "event_id": .string(eventId),
                "cid": .string(item.cid),
                "group_generation": .uint(item.groupGeneration),
                "epoch": .uint(item.epoch),
                "accepted_at": .uint(B09ExternalCommitResyncTests.acceptedAtSec),
                "payload_sha256": .string(commitSha),
                "provenance": .string("bellboy_transition_v1")
            ])
            let receipt = InlineExternalJoinReceiptPayload(
                version: 1,
                operationId: item.operationId,
                cid: item.cid,
                state: "accepted",
                deliveryPending: false,
                groupGeneration: item.groupGeneration,
                epoch: item.epoch,
                groupId: nil,
                commitSha256: commitSha,
                groupInfoSha256: giSha,
                eventId: eventId,
                acceptedAt: B09ExternalCommitResyncTests.acceptedAt,
                acceptanceContext: context
            )
            let cursor = ExternalJoinAcceptanceCursorPayload(
                createdAt: B09ExternalCommitResyncTests.acceptedAt,
                eventId: eventId,
                ordering: ExternalJoinAcceptanceCursorPayload.canonicalOrdering,
                visibilityModel: "snapshot_read_committed_with_overlap",
                recommendedOverlapMs: 2_000
            )
            return (receipt, cursor)
        }

        func submitBatchExternalJoin(_ body: BatchExternalJoinRequestBody) async throws -> BatchExternalJoinResponseBody {
            let callIndex = batchPostCalls.withValue { count -> Int in
                count += 1
                return count
            }
            recordedItems.withValue { $0.append(contentsOf: body.items) }

            if callIndex == 1 {
                // Ambiguous initial batch POST #1: sibling A commits on server before timeout;
                // resync B and sibling C appear `not_found` on receipts/batch!
                for item in body.items {
                    initialItemByCid.withValue { $0[item.cid] = item }
                    if item.cid == siblingACid {
                        try onAccept(item.cid, item)
                        acceptedSiblingAByOpId.withValue { $0[item.operationId] = item }
                    }
                }
                throw URLError(.timedOut)
            }

            // Replay batch POST #2 (`resubmitNotFoundCandidates`):
            // sibling C settles cleanly, while resync B hits per-item `resync_cooldown_exceeded`!
            let results = try body.items.map { item -> BatchExternalJoinItemResult in
                if item.cid == resyncBCid {
                    return BatchExternalJoinItemResult(
                        cid: item.cid,
                        operationId: item.operationId,
                        status: "error",
                        errorCode: "resync_cooldown_exceeded",
                        retryAfterSeconds: 240,
                        message: "External commit resync cooldown exceeded; retry later",
                        retryable: true
                    )
                }
                try onAccept(item.cid, item)
                let (receipt, cursor) = makeAcceptedReceipt(for: item)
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

        func fetchExternalJoinReceiptsBatch(_ body: BatchExternalJoinReceiptsRequestBody) async throws -> BatchExternalJoinReceiptsResponseBody {
            receiptBatchCalls.withValue { $0 += 1 }
            let acceptedA = acceptedSiblingAByOpId.current
            let results = body.items.map { query -> BatchExternalJoinReceiptItemResult in
                if let item = acceptedA[query.operationId] {
                    let (receipt, cursor) = makeAcceptedReceipt(for: item)
                    return BatchExternalJoinReceiptItemResult(
                        cid: query.cid,
                        operationId: query.operationId,
                        status: "accepted",
                        deliveryPending: false,
                        externalJoinReceipt: receipt,
                        acceptanceCursor: cursor
                    )
                }
                return BatchExternalJoinReceiptItemResult(
                    cid: query.cid,
                    operationId: query.operationId,
                    status: "not_found",
                    retryable: true
                )
            }
            return BatchExternalJoinReceiptsResponseBody(results: results)
        }

        func reconcileSingleExternalJoinReceipt(candidate: BatchExternalJoinPreparedCandidate) async throws -> BatchExternalJoinSingleReceiptOutcome {
            .outcomeUnknown
        }

        func fallbackSingleExternalJoin(descriptor: BatchExternalJoinChannelDescriptor, isForeground: Bool) async throws {}
    }

    func testBatchReplayCooldown_PreservesReceiptAndPendingMarker_SettlesSiblings_BlocksDuringCooldown_AndRecoversViaFreeAcceptedReceipt() async throws {
        let userId = "b09-parity15-batch-replay-user"
        let cidAString = "team:\(Self.testProject):b09-parity15-batch-sibling-a"
        let cidBString = "team:\(Self.testProject):b09-parity15-batch-resync-b"
        let cidCString = "team:\(Self.testProject):b09-parity15-batch-sibling-c"
        let cidA = try ChannelId(cid: cidAString)
        let cidB = try ChannelId(cid: cidBString)
        let cidC = try ChannelId(cid: cidCString)

        let peerA = try OpenMlsPeer(cid: cidAString, userId: "peer-a")
        let peerB = try OpenMlsPeer(cid: cidBString, userId: "peer-b")
        let peerC = try OpenMlsPeer(cid: cidCString, userId: "peer-c")
        let t0 = "2026-11-19T12:00:00Z"

        var oldLeafIndexB: UInt32 = 0
        let f = try makeFixture(userId: userId, prepare: { client in
            let wb = try peerB.addMember(keyPackageBytes: XCTUnwrap(client.getKeyPackage()))
            let groupB = try client.joinWithWelcome(cid: cidBString, welcome: wb.welcome, ratchetTree: wb.ratchetTree, expectedEpoch: 1)
            oldLeafIndexB = groupB.ownLeafIndex()
        })
        defer { f.cleanup() }

        let inboxStore = E2eeDurableInboxStore(database: f.db)
        let fakeNow = LockedBox<TimeInterval>(1_800_000_000)
        f.repo.resyncCoordinator.nowEpochSeconds = { fakeNow.current }

        try peerB.advanceEpochs(5)

        let historyMsgId = "00000000-0000-4000-8000-000000000920"
        let historyText = "batch-replay-cooldown-history-plaintext"
        let pendingMsgId = "00000000-0000-4000-8000-000000000921"
        let pendingCipherBytes = Data("pending-undecrypted-ciphertext-batch-p15".utf8)

        let rowA = channelRow(cidAString, userId: userId, mlsEpoch: Int(peerA.group.epoch()), createdAt: t0)
        let rowB = channelRow(cidBString, userId: userId, mlsEpoch: Int(peerB.group.epoch()), createdAt: t0)
        let rowC = channelRow(cidCString, userId: userId, mlsEpoch: Int(peerC.group.epoch()), createdAt: t0)
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: try decodeChannelPayload(rowA), query: nil, cache: nil)
            let channelB = try session.saveChannel(payload: try decodeChannelPayload(rowB), query: nil, cache: nil)
            _ = try session.saveChannel(payload: try decodeChannelPayload(rowC), query: nil, cache: nil)
            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            self.seedStoredMessage(
                id: historyMsgId,
                cidString: cidBString,
                channel: channelB,
                text: historyText,
                encryptedData: Data("hist-cipher-batch-p15".utf8),
                mlsEpoch: 1,
                decryptedText: historyText,
                createdAt: Date(timeIntervalSince1970: 1_798_000_000),
                in: ctx
            )
            self.seedStoredMessage(
                id: pendingMsgId,
                cidString: cidBString,
                channel: channelB,
                text: "",
                encryptedData: pendingCipherBytes,
                mlsEpoch: 7,
                decryptedText: nil,
                createdAt: Date(timeIntervalSince1970: 1_798_000_100),
                in: ctx
            )
        }

        f.repo.setRetainedReplayBlock(cidBString, blocked: true)
        f.api.roots = [rowA, rowB, rowC]
        f.api.generationEpochByCid[cidBString] = Int(peerB.group.epoch())

        let giA = try peerA.groupInfoBytes()
        let giB = try peerB.groupInfoBytes()
        let giC = try peerC.groupInfoBytes()
        let transport = LiveBatchReplayCooldownTransport(
            groupInfoByCid: [
                cidAString: (giA, peerA.group.epoch(), nil),
                cidBString: (giB, peerB.group.epoch(), "active_member_recovery"),
                cidCString: (giC, peerC.group.epoch(), nil)
            ],
            siblingACid: cidAString,
            resyncBCid: cidBString,
            siblingCCid: cidCString,
            onAccept: { cid, item in
                if cid == cidAString {
                    try peerA.processExternalCommit(Data(item.commit))
                } else if cid == cidCString {
                    try peerC.processExternalCommit(Data(item.commit))
                }
            }
        )
        let liveStorage = f.repo.makeBatchExternalJoinStorageAdapter()
        let scheduler = UnifiedSyncScheduler()
        let coordinator = BatchExternalJoinCoordinator(
            config: BatchExternalJoinConfig(profile: .standard),
            transport: transport,
            storage: liveStorage,
            scheduler: scheduler
        )

        let descriptors = [
            BatchExternalJoinChannelDescriptor(cid: cidA, sortRank: 0, replaceRetainedGroup: false),
            BatchExternalJoinChannelDescriptor(
                cid: cidB,
                sortRank: 1,
                requiresActiveMemberRecovery: true,
                replaceRetainedGroup: true
            ),
            BatchExternalJoinChannelDescriptor(cid: cidC, sortRank: 2, replaceRetainedGroup: false)
        ]

        // Step 1: Execute batch -> POST #1 times out ambiguously -> receipts/batch settles A,
        // marks B & C `not_found` -> replay POST #2 settles sibling C and returns per-item
        // `resync_cooldown_exceeded` (240s) for B!
        let report1 = await coordinator.execute(channels: descriptors, autoSelectTopForeground: false)
        XCTAssertTrue(report1.usedBatchMode)
        XCTAssertEqual(report1.outcomesByCid[cidAString], .accepted, "Unaffected sibling A MUST settle cleanly")
        XCTAssertEqual(report1.outcomesByCid[cidCString], .accepted, "Unaffected sibling C MUST settle cleanly in replay batch")
        XCTAssertEqual(report1.outcomesByCid[cidBString], .cooldownDeferred(retryAfterSeconds: 240))
        XCTAssertEqual(transport.batchPostCalls.current, 2)
        XCTAssertEqual(transport.receiptBatchCalls.current, 1)
        XCTAssertEqual(f.repo.resyncState(for: cidB).attemptCount, 2)
        XCTAssertEqual(f.repo.resyncCoordinator.remainingCooldownSeconds(for: cidBString), 240)

        // Verify both batch POSTs for B used the exact same operation_id!
        let bItems = transport.recordedItems.current.filter { $0.cid == cidBString }
        XCTAssertEqual(bItems.count, 2)
        let originalBatchItemB = try XCTUnwrap(bItems.first)
        XCTAssertEqual(Set(bItems.map(\.operationId)), [originalBatchItemB.operationId])
        XCTAssertEqual(originalBatchItemB.isResync, true)

        // Crucial B09-PARITY-15 invariants: BOTH prepared local receipt AND pending generation
        // marker for B MUST survive batch replay cooldown intact!
        let preservedMarkerB = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: cidBString))
        let preservedBodyBytesB = try XCTUnwrap(preservedMarkerB.externalJoinBody)
        let preservedBodyObjB = try XCTUnwrap(JSONSerialization.jsonObject(with: preservedBodyBytesB) as? [String: Any])
        XCTAssertEqual(preservedBodyObjB["operation_id"] as? String, originalBatchItemB.operationId)
        XCTAssertEqual(preservedMarkerB.isResync, true)
        XCTAssertEqual(preservedMarkerB.removedOwnLeafIndex, oldLeafIndexB)

        let preservedProofB = try XCTUnwrap(try inboxStore.localJoinReceiptProof(accountId: userId, scopeCid: cidBString))
        XCTAssertEqual(preservedProofB.status, .prepared)
        XCTAssertEqual(preservedProofB.epoch, originalBatchItemB.epoch)
        XCTAssertEqual(preservedProofB.commitHash, Data(SHA256.hash(data: Data(originalBatchItemB.commit))))

        // Step 2: While cooldown is active (+40s -> 200s remaining), BOTH batch re-execution AND
        // single recovery against `outcome_unknown` MUST issue 0 POSTs and preserve both records!
        fakeNow.withValue { $0 += 40 }
        let giBeforeBlocked = transport.batchGiCalls.current
        let batchPostsBeforeBlocked = transport.batchPostCalls.current
        let report2 = await coordinator.execute(channels: [descriptors[1]], autoSelectTopForeground: false)
        XCTAssertEqual(report2.outcomesByCid[cidBString], .cooldownDeferred(retryAfterSeconds: 200))
        XCTAssertEqual(transport.batchGiCalls.current, giBeforeBlocked, "0 batch GI calls during active cooldown")
        XCTAssertEqual(transport.batchPostCalls.current, batchPostsBeforeBlocked, "0 batch POSTs during active cooldown")

        let extCommitEventIdB = "00000000-0000-4000-8000-000000000922"
        f.api.seedUndeliveredOperation(
            operationId: originalBatchItemB.operationId,
            cid: cidBString,
            body: preservedBodyObjB,
            eventId: extCommitEventIdB
        )
        let singleBlockedError: Error? = await withCheckedContinuation { cont in
            f.repo.externalJoinChannel(cid: cidB, requiresActiveMemberRecovery: true, replaceRetainedGroup: true) { error in
                cont.resume(returning: error)
            }
        }
        let localCooldown = singleBlockedError as? ExternalJoinResyncCooldownError
        XCTAssertNotNil(localCooldown)
        XCTAssertEqual(localCooldown?.retryAfterSeconds, 200)
        XCTAssertEqual(localCooldown?.source, "local_cooldown")
        XCTAssertEqual(f.api.externalJoinPostCount, 0, "0 single POSTs while cooldown is active")
        XCTAssertEqual(f.client.loadPendingGenerationJoin(cid: cidBString), preservedMarkerB)
        XCTAssertEqual(try inboxStore.localJoinReceiptProof(accountId: userId, scopeCid: cidBString), preservedProofB)

        // Step 3: Delayed canonical `accepted` receipt arrives on Bellboy for the exact original
        // batch `operation_id` while cooldown is STILL active!
        try peerB.processExternalCommit(Data(originalBatchItemB.commit))
        let postResyncMsgIdB = "00000000-0000-4000-8000-000000000923"
        let postResyncTextB = "post-resync-batch-p15-msg"
        let postResyncCipherB = try peerB.encryptApplicationMessage(text: postResyncTextB)
        try f.db.writeAndWait { session in
            let ctx = try XCTUnwrap(session as? NSManagedObjectContext)
            let ch = try XCTUnwrap(session.channel(cid: cidB))
            self.seedStoredMessage(
                id: postResyncMsgIdB,
                cidString: cidBString,
                channel: ch,
                text: "",
                encryptedData: postResyncCipherB.ciphertext,
                mlsEpoch: Int64(postResyncCipherB.epoch),
                decryptedText: nil,
                createdAt: Date(),
                in: ctx
            )
        }
        let commitB64B = Data(originalBatchItemB.commit).base64EncodedString()
        let extCommitEventB = makeExternalCommitSyncEvent(
            cidString: cidBString,
            eventId: extCommitEventIdB,
            createdAt: Self.acceptedAt,
            epoch: Int(originalBatchItemB.epoch),
            commitBase64: commitB64B,
            deviceId: try XCTUnwrap(f.client.currentDeviceId),
            userId: userId
        )
        f.api.syncHandler = { _ in
            let next: [String: Any] = ["created_at": Self.acceptedAt, "event_id": extCommitEventIdB]
            return .success([
                "channels": [
                    cidBString: ["events": [extCommitEventB], "has_more": false, "next_cursor": next]
                ]
            ])
        }
        f.api.seedAcceptedOperation(
            operationId: originalBatchItemB.operationId,
            cid: cidBString,
            body: preservedBodyObjB,
            eventId: extCommitEventIdB
        )

        let receiptsBeforeAccepted = f.api.receiptGetCount
        let finalReadiness: E2eeChannelReadiness = await withCheckedContinuation { cont in
            f.repo.ensureE2eeReady(for: cidB, userInitiatedRetry: false) { state in
                cont.resume(returning: state)
            }
        }
        XCTAssertEqual(finalReadiness, .ready)
        XCTAssertGreaterThan(f.api.receiptGetCount, receiptsBeforeAccepted)
        XCTAssertEqual(f.api.externalJoinPostCount, 0, "Delayed canonical accepted recovery MUST issue 0 extra single POSTs")
        XCTAssertEqual(transport.batchPostCalls.current, 2, "Delayed canonical accepted recovery MUST issue 0 extra batch POSTs")
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cidBString))
        XCTAssertEqual(f.repo.resyncState(for: cidB).attemptCount, 0)
        XCTAssertNil(f.repo.resyncCoordinator.remainingCooldownSeconds(for: cidBString))
        XCTAssertEqual(try f.client.loadGroup(with: cidBString).epoch(), peerB.group.epoch())

        // Verify post-resync pending ciphertext auto-decrypts AND both historical plaintext & pending ciphertext survived intact!
        awaitCondition {
            var decrypted: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                f.db.backgroundReadOnlyContext.refreshAllObjects()
                decrypted = MessageDecryptDTO.load(messageId: postResyncMsgIdB, context: f.db.backgroundReadOnlyContext)?.text
            }
            return decrypted == postResyncTextB
        }

        var preservedHistoryTextB: String?
        var preservedPendingCipherB: Data?
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            preservedHistoryTextB = MessageDecryptDTO.load(messageId: historyMsgId, context: f.db.backgroundReadOnlyContext)?.text
            preservedPendingCipherB = MessageDTO.load(id: pendingMsgId, context: f.db.backgroundReadOnlyContext)?.encryptedData
        }
        XCTAssertEqual(preservedHistoryTextB, historyText)
        XCTAssertEqual(preservedPendingCipherB, pendingCipherBytes)
    }
}
