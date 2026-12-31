//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import XCTest
import open_mls_ios
@testable import ErmisChat

final class B04E2eeInviteJoinModeTests: XCTestCase {

    // MARK: - Test Helpers

    private final class B04SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class B04MockAPIClient: APIClient {
        let lock = NSLock()
        var capabilitiesCalls = 0
        var consumeBatchBodies: [ConsumeKeyPackagesBatchRequestBody] = []
        var createChannelRequests: [(query: ChannelQuery, bodyJSON: [String: Any])] = []
        var createTopicRequests: [(query: ChannelQuery, bodyJSON: [String: Any])] = []
        var editTopicRequests: [(query: ChannelQuery, bodyJSON: [String: Any])] = []
        var channelDetailUpdateRequests: [(cid: ChannelId, bodyJSON: [String: Any])] = []
        var channelUpdateRequests: [(cid: String, needDeviceId: Bool, bodyJSON: [String: Any])] = []
        var acceptInviteCalls: [ChannelId] = []
        var getGroupInfoCalls: [ChannelId] = []
        var externalJoinCalls: [(cid: ChannelId, body: ExternalJoinRequestBody)] = []
        var atomicJoinReceipts: [String: [String: Any]] = [:]
        var scopeSyncCalls = 0
        var lastSubmittedGroupInfo: Data?

        var capabilitiesHandler: ((@escaping (Result<ServerCapabilitiesPayload, Error>) -> Void) -> Void)?
        var consumeBatchHandler: ((ConsumeKeyPackagesBatchRequestBody, @escaping (Result<ConsumeKeyPackagesPayload, Error>) -> Void) -> Void)?
        var createChannelHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var createTopicHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var editTopicHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var channelDetailUpdateHandler: ((ChannelId, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var updateChannelQueryHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var channelUpdateHandler: ((@escaping (Result<EmptyResponse, Error>) -> Void) -> Void)?
        var acceptInviteHandler: ((ChannelId, @escaping (Result<AcceptInviteResponseBody, Error>) -> Void) -> Void)?
        var mlsGenerationHandler: ((ChannelId, @escaping (Result<MlsGenerationStatePayload, Error>) -> Void) -> Void)?
        var getGroupInfoHandler: ((ChannelId, @escaping (Result<GroupInfoPayload, Error>) -> Void) -> Void)?
        var externalJoinHandler: ((ChannelId, ExternalJoinRequestBody, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var scopeSyncHandler: ((E2eSyncRequestBody, @escaping (Result<E2eSyncPayload, Error>) -> Void) -> Void)?

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            switch endpoint.path {
            case .capabilities:
                lock.lock()
                capabilitiesCalls += 1
                let handler = capabilitiesHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(ServerCapabilitiesPayload.fallback as! Response))
                }
            case .consumeKeyPackagesBatch:
                guard let body = endpoint.body as? ConsumeKeyPackagesBatchRequestBody else {
                    completion(.failure(ClientError.Unexpected("bad batch body")))
                    return
                }
                lock.lock()
                consumeBatchBodies.append(body)
                let handler = consumeBatchHandler
                lock.unlock()
                if let handler {
                    handler(body) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let empty = try! JSONDecoder().decode(Response.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
                    completion(.success(empty))
                }
            case .createChannel:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad createChannel body")))
                    return
                }
                let encodedData = (try? JSONEncoder.ermis.encode(q)) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                createChannelRequests.append((query: q, bodyJSON: json))
                if let gi = q.channelPayload?.groupInfo { lastSubmittedGroupInfo = Data(gi) }
                let handler = createChannelHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let resolvedCid = q.channelPayload?.cid ?? q.cid ?? (try! ChannelId(cid: "team:\(q.projectId):created"))
                    completion(.success(Self.makeChannelPayload(
                        cid: resolvedCid,
                        mlsEnabled: q.mlsEnabled == true,
                        inviteJoinMode: q.channelPayload?.e2eeInviteJoinMode
                    ) as! Response))
                }
            case .createTopic:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad createTopic body")))
                    return
                }
                let encodedData = (try? JSONEncoder.ermis.encode(q)) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                createTopicRequests.append((query: q, bodyJSON: json))
                if let gi = q.channelPayload?.groupInfo { lastSubmittedGroupInfo = Data(gi) }
                let handler = createTopicHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let resolvedCid = q.channelPayload?.cid ?? q.cid!
                    completion(.success(Self.makeChannelPayload(
                        cid: resolvedCid,
                        mlsEnabled: q.mlsEnabled == true,
                        gate: q.channelPayload?.gate,
                        inviteJoinMode: q.channelPayload?.e2eeInviteJoinMode
                    ) as! Response))
                }
            case .editTopic:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad editTopic body")))
                    return
                }
                let encodedData = (try? JSONEncoder.ermis.encode(q)) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                editTopicRequests.append((query: q, bodyJSON: json))
                let handler = editTopicHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let resolvedCid = q.topicCid ?? q.cid!
                    completion(.success(Self.makeChannelPayload(
                        cid: resolvedCid,
                        parentCid: q.parentCid,
                        mlsEnabled: true,
                        gate: true,
                        inviteJoinMode: q.channelPayload?.e2eeInviteJoinMode
                    ) as! Response))
                }
            case .channelDetailUpdate(let cid):
                let encodedData = (try? JSONEncoder.ermis.encode(AnyEncodable(endpoint.body ?? EmptyBody()))) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                channelDetailUpdateRequests.append((cid: cid, bodyJSON: json))
                let handler = channelDetailUpdateHandler
                lock.unlock()
                if let handler {
                    handler(cid) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let dataDict = json["data"] as? [String: Any]
                    let mode = (dataDict?["e2ee_invite_join_mode"] as? String).flatMap(E2eeInviteJoinMode.init(rawValue:))
                    completion(.success(Self.makeChannelPayload(
                        cid: cid,
                        mlsEnabled: true,
                        inviteJoinMode: mode
                    ) as! Response))
                }
            case .updateChannel:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad updateChannel query")))
                    return
                }
                lock.lock()
                let handler = updateChannelQueryHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(Self.makeChannelPayload(cid: q.cid!, mlsEnabled: true) as! Response))
                }
            case .channelUpdate(let apiPath):
                let encodedData = (try? JSONEncoder.ermis.encode(AnyEncodable(endpoint.body ?? EmptyBody()))) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                channelUpdateRequests.append((cid: apiPath, needDeviceId: endpoint.needDeviceId, bodyJSON: json))
                let handler = channelUpdateHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(EmptyResponse() as! Response))
                }
            case .invite(let cid, let action) where action == "accept":
                lock.lock()
                acceptInviteCalls.append(cid)
                let handler = acceptInviteHandler
                lock.unlock()
                if let handler {
                    handler(cid) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(AcceptInviteResponseBody() as! Response))
                }
            case .mlsGeneration(let cid):
                lock.lock()
                let handler = mlsGenerationHandler
                lock.unlock()
                if let handler {
                    handler(cid) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let json = #"""
                    {
                      "group_generation": 0,
                      "current_epoch": 1,
                      "membership_version": "mv-1",
                      "state": "activated",
                      "reason": "repair_won_race",
                      "retryable": false,
                      "capability": {
                        "protocol_version": 1,
                        "automatic_enabled": true,
                        "repair_timeout_seconds": 900,
                        "max_group_info_bytes": 65536,
                        "max_ratchet_tree_bytes": 131072,
                        "max_welcome_recipients": 100,
                        "max_welcome_bytes": 131072
                      }
                    }
                    """#
                    let decoded = try! JSONDecoder.default.decode(MlsGenerationStatePayload.self, from: Data(json.utf8))
                    completion(.success(decoded as! Response))
                }
            case .getGroupInfo(let cid):
                lock.lock()
                getGroupInfoCalls.append(cid)
                let handler = getGroupInfoHandler
                let gi = lastSubmittedGroupInfo ?? Data([1, 2, 3])
                lock.unlock()
                if let handler {
                    handler(cid) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(Self.makeGroupInfoPayload(cid: cid, groupInfo: gi, epoch: 1) as! Response))
                }
            case .externalJoin(let cid):
                let encodedData: Data?
                if let raw = endpoint.body as? Data {
                    encodedData = raw
                } else if let direct = endpoint.body as? ExternalJoinRequestBody {
                    encodedData = try? JSONEncoder.ermis.encode(direct)
                } else {
                    encodedData = nil
                }
                guard let encodedData,
                      let json = try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any],
                      let commitB64 = json["commit"] as? String,
                      let commitData = Data(base64Encoded: commitB64),
                      let giB64 = json["group_info"] as? String,
                      let giData = Data(base64Encoded: giB64),
                      let opId = json["operation_id"] as? String else {
                    completion(.failure(ClientError.Unexpected("bad externalJoin body")))
                    return
                }
                let epoch = (json["epoch"] as? NSNumber)?.intValue ?? 0
                let groupGen = (json["group_generation"] as? NSNumber)?.intValue ?? 0
                let groupIdB64 = json["group_id"] as? String
                let groupIdData = groupIdB64.flatMap { Data(base64Encoded: $0) }
                let body = ExternalJoinRequestBody(
                    commit: commitData,
                    epoch: epoch,
                    groupInfo: giData,
                    operationId: opId,
                    groupGeneration: groupGen,
                    groupId: groupIdData
                )
                let sha256Hex: (Data) -> String = { data in
                    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                }
                var receipt: [String: Any] = [
                    "version": 1,
                    "operation_id": opId,
                    "cid": cid.rawValue,
                    "state": "accepted",
                    "group_generation": groupGen,
                    "epoch": epoch,
                    "commit_sha256": sha256Hex(commitData),
                    "group_info_sha256": sha256Hex(giData),
                    "event_id": UUID().uuidString.lowercased(),
                ]
                if groupGen > 0, let groupIdB64 {
                    receipt["group_id"] = groupIdB64
                }
                lock.lock()
                atomicJoinReceipts[opId] = receipt
                externalJoinCalls.append((cid: cid, body: body))
                let handler = externalJoinHandler
                lock.unlock()
                if let handler {
                    handler(cid, body) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(Self.makeChannelPayload(
                        cid: cid,
                        mlsEnabled: true,
                        mlsEpoch: body.epoch,
                        groupGeneration: UInt64(body.groupGeneration)
                    ) as! Response))
                }
            case .mlsControl(let controlPath) where controlPath.contains("/external_join/operations/"):
                let opId = controlPath.components(separatedBy: "/external_join/operations/").last ?? ""
                lock.lock()
                let stored = atomicJoinReceipts[opId]
                lock.unlock()
                let payloadObj: [String: Any] = stored ?? [
                    "version": 1,
                    "operation_id": opId,
                    "cid": "",
                    "state": "outcome_unknown",
                ]
                do {
                    let data = try JSONSerialization.data(withJSONObject: payloadObj)
                    let decoded = try JSONDecoder.default.decode(Response.self, from: data)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }
            case .e2eSync:
                guard let body = endpoint.body as? E2eSyncRequestBody else {
                    completion(.failure(ClientError.Unexpected("bad e2eSync body")))
                    return
                }
                lock.lock()
                scopeSyncCalls += 1
                let handler = scopeSyncHandler
                lock.unlock()
                if let handler {
                    handler(body) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let empty = try! JSONDecoder.default.decode(E2eSyncPayload.self, from: Data(#"{"channels":{}}"#.utf8))
                    completion(.success(empty as! Response))
                }
            default:
                completion(.failure(ClientError.Unexpected("unmocked endpoint \(endpoint.path.value)")))
            }
        }

        static func makeChannelPayload(
            cid: ChannelId,
            parentCid: ChannelId? = nil,
            mlsEnabled: Bool,
            mlsEpoch: Int = 1,
            gate: Bool? = nil,
            inviteJoinMode: E2eeInviteJoinMode? = nil,
            groupGeneration: UInt64? = nil,
            members: [(userId: String, role: String)] = [("alice", "owner")]
        ) -> ChannelPayload {
            var channelObj: [String: Any] = [
                "cid": cid.rawValue,
                "id": cid.id,
                "type": cid.type.rawValue,
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:00:00.000Z",
                "member_count": members.count,
                "mls_enabled": mlsEnabled,
                "mls_epoch": mlsEnabled ? mlsEpoch : 0,
                "members": members.map { m in
                    [
                        "user_id": m.userId,
                        "channel_role": m.role,
                        "user": ["id": m.userId, "name": m.userId],
                        "created_at": "2026-12-30T00:00:00.000Z",
                        "updated_at": "2026-12-30T00:00:00.000Z",
                    ] as [String: Any]
                },
            ]
            if let parentCid { channelObj["parent_cid"] = parentCid.rawValue }
            if let gate { channelObj["gate"] = gate }
            if mlsEnabled, let inviteJoinMode {
                channelObj["e2ee_invite_join_mode"] = inviteJoinMode.rawValue
            }
            if mlsEnabled, let groupGeneration {
                channelObj["e2ee"] = [
                    "cid": cid.rawValue,
                    "group_generation": groupGeneration,
                    "epoch": mlsEpoch,
                    "group_info": ["status": "ready", "ready": true, "epoch": mlsEpoch],
                ] as [String: Any]
            }
            let root: [String: Any] = [
                "channel": channelObj,
                "messages": [],
                "read": [],
            ]
            let data = try! JSONSerialization.data(withJSONObject: root)
            return try! JSONDecoder.default.decode(ChannelPayload.self, from: data)
        }

        static func makeGroupInfoPayload(
            cid: ChannelId,
            groupInfo: Data,
            epoch: Int,
            groupGeneration: Int = 0,
            groupId: Data? = nil,
            activeMemberRecovery: Bool = true
        ) -> GroupInfoPayload {
            var obj: [String: Any] = [
                "channel": [
                    "id": cid.id,
                    "type": cid.type.rawValue,
                    "cid": cid.rawValue,
                    "mls_enabled": true,
                    "mls_epoch": epoch,
                    "created_at": "2026-12-30T00:00:00Z",
                    "updated_at": "2026-12-30T00:00:00Z",
                ],
                "group_info": groupInfo.base64EncodedString(),
                "epoch": epoch,
                "hash": "sha256-b04-fixture",
                "is_stale": false,
                "group_generation": groupGeneration,
                "group_id": groupId?.base64EncodedString() ?? NSNull(),
            ]
            if activeMemberRecovery {
                obj["external_join_prerequisite"] = ["reason": "active_member_recovery"]
            }
            let data = try! JSONSerialization.data(withJSONObject: obj)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try! decoder.decode(GroupInfoPayload.self, from: data)
        }
    }

    private struct Harness {
        let root: URL
        let suite: String
        let defaults: UserDefaults
        let deviceStore: MlsDeviceIdStore
        let client: MlsClient
        let db: DatabaseContainer
        let eventCenter: EventNotificationCenter
        let api: B04MockAPIClient
        let repo: E2eRepository
        let updater: ChannelUpdater
        let pregeneratedKeyPackages: [Data]

        func tearDown() {
            repo.reset()
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private func makeHarness(userId: String = "alice", pregenerateKeyPackageCount: Int = 0) throws -> Harness {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b04-ios-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "b04.ios.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: B04SecureStore())
        let client = MlsClient(storageFolderURL: dir, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: userId)
        let pregeneratedKeyPackages: [Data]
        if pregenerateKeyPackageCount > 0 {
            pregeneratedKeyPackages = try client.generateKeyPackageBatch(count: pregenerateKeyPackageCount).map(\.0)
        } else {
            pregeneratedKeyPackages = []
        }

        let db = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !db.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let base = URL(string: "https://bellboy.test")!
        let enc = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        enc.deviceIdStore = deviceStore
        let dec = DefaultRequestDecoder()
        let cfg = URLSessionConfiguration.ephemeral
        let api = B04MockAPIClient(
            sessionConfiguration: cfg,
            requestEncoder: enc,
            requestDecoder: dec,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: enc, decoder: dec, sessionConfiguration: cfg)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: cfg))
        )
        let eventCenter = EventNotificationCenter(database: db)
        let repo = E2eRepository(
            database: db,
            eventNotificationCenter: eventCenter,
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
        return Harness(
            root: dir,
            suite: suite,
            defaults: defaults,
            deviceStore: deviceStore,
            client: client,
            db: db,
            eventCenter: eventCenter,
            api: api,
            repo: repo,
            updater: updater,
            pregeneratedKeyPackages: pregeneratedKeyPackages
        )
    }

    private func makeStandaloneMlsClient(userId: String) throws -> (client: MlsClient, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b04-standalone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "b04.standalone.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: B04SecureStore())
        let client = MlsClient(storageFolderURL: dir, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: userId)
        return (client, {
            try? client.reset()
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        })
    }

    private func makeSiblingKeyPackageBytes(userId: String) throws -> (bytes: [UInt8], cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b04-peer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "b04.peer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: B04SecureStore())
        let peerClient = MlsClient(storageFolderURL: dir, deviceIdStore: deviceStore, userDefaults: defaults)
        try peerClient.setup(with: userId)
        let batch = try peerClient.generateKeyPackageBatch(count: 1)
        let bytes = Array(batch[0].0)
        return (bytes, {
            try? peerClient.reset()
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        })
    }

    // MARK: - 1. Models, Defaults, Core Data Persistence, Model 12 -> 13 Lightweight Migration & Events

    func testEnumRawValuesAndDefaultsByChannelType() throws {
        XCTAssertEqual(E2eeInviteJoinMode.welcome.rawValue, "welcome")
        XCTAssertEqual(E2eeInviteJoinMode.externalJoin.rawValue, "external_join")
        XCTAssertEqual(E2eeInviteJoinMode.defaultMode(for: .messaging), .welcome)
        XCTAssertEqual(E2eeInviteJoinMode.defaultMode(for: .team), .externalJoin)
        XCTAssertEqual(E2eeInviteJoinMode.defaultMode(for: .topic), .externalJoin)
        XCTAssertEqual(E2eeInviteJoinMode.defaultMode(for: .general), .externalJoin)
        XCTAssertEqual(E2eeInviteJoinMode.defaultMode(for: .meeting), .externalJoin)
        XCTAssertFalse(E2eeInviteJoinMode.welcome.isExternalJoin)
        XCTAssertTrue(E2eeInviteJoinMode.externalJoin.isExternalJoin)
    }

    func testCoreDataLightweightMigrationFromModel12ToModel13PreservesExistingData() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b04-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("ermis.sqlite")
        let momdURL = try XCTUnwrap(Bundle.ermisChat.url(forResource: "ErmisChatModel", withExtension: "momd"))
        let model12URL = momdURL.appendingPathComponent("ErmisChatModel 12.mom")
        let model12 = try XCTUnwrap(NSManagedObjectModel(contentsOf: model12URL))

        // Populate Model 12 store with an E2EE ChannelDTO + MessageDecryptDTO.
        do {
            let coord12 = NSPersistentStoreCoordinator(managedObjectModel: model12)
            let store12 = try coord12.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL)
            defer { try? coord12.remove(store12) }
            let ctx12 = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            ctx12.persistentStoreCoordinator = coord12
            var saveError: Error?
            ctx12.performAndWait {
                let ch = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: ctx12)
                ch.setValue("team:11111111-1111-1111-1111-111111111111:legacy-ch", forKey: "cid")
                ch.setValue("team", forKey: "typeRawValue")
                ch.setValue(Date(), forKey: "createdAt")
                ch.setValue(Date(), forKey: "updatedAt")
                ch.setValue(Date(), forKey: "defaultSortingAt")
                ch.setValue(true, forKey: "mlsEnabled")
                ch.setValue(Int64(4), forKey: "mlsEpoch")

                let dec = NSEntityDescription.insertNewObject(forEntityName: "MessageDecryptDTO", into: ctx12)
                dec.setValue("msg-m12-1", forKey: "messageId")
                dec.setValue("preserved-secret-plaintext", forKey: "text")
                do { try ctx12.save() } catch { saveError = error }
            }
            if let saveError { throw saveError }
        }

        // Open with current Model 13 using lightweight migration.
        let model13 = try XCTUnwrap(NSManagedObjectModel(contentsOf: momdURL))
        let coord13 = NSPersistentStoreCoordinator(managedObjectModel: model13)
        let options: [AnyHashable: Any] = [
            NSMigratePersistentStoresAutomaticallyOption: true,
            NSInferMappingModelAutomaticallyOption: true,
        ]
        let store13 = try coord13.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: options)
        defer { try? coord13.remove(store13) }

        let ctx13 = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        ctx13.persistentStoreCoordinator = coord13
        ctx13.performAndWait {
            let cid = try! ChannelId(cid: "team:11111111-1111-1111-1111-111111111111:legacy-ch")
            let dto = ChannelDTO.load(cid: cid, context: ctx13)
            XCTAssertNotNil(dto)
            XCTAssertEqual(dto?.mlsEnabled, true)
            XCTAssertEqual(dto?.mlsEpoch, 4)
            XCTAssertNil(dto?.e2eeInviteJoinMode)
            XCTAssertNil(dto?.mlsGroupGeneration)

            dto?.e2eeInviteJoinMode = .externalJoin
            dto?.mlsGroupGeneration = NSNumber(value: 2)
            try? ctx13.save()

            let model = try? dto?.asModel()
            XCTAssertEqual(model?.e2eeInviteJoinMode, .externalJoin)
            XCTAssertEqual(model?.effectiveE2eeInviteJoinMode, .externalJoin)
            XCTAssertEqual(model?.mlsGroupGeneration, 2)

            let decReq = NSFetchRequest<NSManagedObject>(entityName: "MessageDecryptDTO")
            let rows = (try? ctx13.fetch(decReq)) ?? []
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.value(forKey: "text") as? String, "preserved-secret-plaintext")
        }
    }

    func testChannelUpdatedAndChannelTopicUpdatedEventsPersistAndSurfaceInviteJoinMode() throws {
        let proj = "11111111-1111-1111-1111-111111111111"
        let parentCid = try ChannelId(cid: "team:\(proj):team-evt")
        let nonGatedTopicCid = try ChannelId(cid: "topic:\(proj):topic-nongated")
        let gatedTopicCid = try ChannelId(cid: "topic:\(proj):topic-gated")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        // Seed parent team + non-gated child topic + gated child topic.
        try h.db.writeAndWait { session in
            _ = try session.saveChannel(
                payload: B04MockAPIClient.makeChannelPayload(
                    cid: parentCid,
                    mlsEnabled: true,
                    inviteJoinMode: .externalJoin
                ),
                query: nil,
                cache: nil
            )
            _ = try session.saveChannel(
                payload: B04MockAPIClient.makeChannelPayload(
                    cid: nonGatedTopicCid,
                    parentCid: parentCid,
                    mlsEnabled: true,
                    gate: false,
                    inviteJoinMode: .externalJoin
                ),
                query: nil,
                cache: nil
            )
            _ = try session.saveChannel(
                payload: B04MockAPIClient.makeChannelPayload(
                    cid: gatedTopicCid,
                    parentCid: parentCid,
                    mlsEnabled: true,
                    gate: true,
                    inviteJoinMode: .externalJoin
                ),
                query: nil,
                cache: nil
            )
        }

        // 1) Process `channel.updated` toggling parent team to `welcome` -> cascades locally to non-gated topic only!
        let teamUpdatedJSON = #"""
        {
          "type": "channel.updated",
          "cid": "\#(parentCid.rawValue)",
          "created_at": "2026-12-30T00:05:00.000Z",
          "user": {"id": "alice", "name": "Alice"},
          "channel": {
            "id": "\#(parentCid.id)",
            "cid": "\#(parentCid.rawValue)",
            "type": "team",
            "mls_enabled": true,
            "mls_epoch": 2,
            "e2ee_invite_join_mode": "welcome",
            "created_at": "2026-12-30T00:00:00.000Z",
            "updated_at": "2026-12-30T00:05:00.000Z",
            "member_count": 2
          }
        }
        """#
        let teamPayload = try JSONDecoder.default.decode(EventPayload.self, from: Data(teamUpdatedJSON.utf8))
        let teamDTO = try XCTUnwrap(try teamPayload.event() as? ChannelUpdatedEventDTO)
        var surfacedTeamEvent: ChannelUpdatedEvent?
        try h.db.writeAndWait { session in
            _ = EventDataProcessorMiddleware().handle(event: teamDTO, session: session)
            surfacedTeamEvent = teamDTO.toDomainEvent(session: session) as? ChannelUpdatedEvent
        }
        XCTAssertEqual(surfacedTeamEvent?.channel.e2eeInviteJoinMode, .welcome)

        h.db.viewContext.performAndWait {
            XCTAssertEqual(ChannelDTO.load(cid: parentCid, context: h.db.viewContext)?.e2eeInviteJoinMode, .welcome)
            XCTAssertEqual(
                ChannelDTO.load(cid: nonGatedTopicCid, context: h.db.viewContext)?.e2eeInviteJoinMode,
                .welcome,
                "Non-gated child topic should inherit updated parent mode"
            )
            XCTAssertEqual(
                ChannelDTO.load(cid: gatedTopicCid, context: h.db.viewContext)?.e2eeInviteJoinMode,
                .externalJoin,
                "Gated child topic MUST retain its independent invite join mode"
            )
        }

        // 2) Process `channel.topic.updated` toggling gated topic to `welcome`.
        let topicUpdatedJSON = #"""
        {
          "type": "channel.topic.updated",
          "cid": "\#(gatedTopicCid.rawValue)",
          "channel_id": "\#(gatedTopicCid.id)",
          "channel_type": "topic",
          "parent_cid": "\#(parentCid.rawValue)",
          "created_at": "2026-12-30T00:06:00.000Z",
          "user": {"id": "alice", "name": "Alice"},
          "channel": {
            "id": "\#(gatedTopicCid.id)",
            "cid": "\#(gatedTopicCid.rawValue)",
            "parent_cid": "\#(parentCid.rawValue)",
            "type": "topic",
            "gate": true,
            "mls_enabled": true,
            "mls_epoch": 3,
            "e2ee_invite_join_mode": "welcome",
            "created_at": "2026-12-30T00:00:00.000Z",
            "updated_at": "2026-12-30T00:06:00.000Z",
            "member_count": 2
          }
        }
        """#
        let topicPayload = try JSONDecoder.default.decode(EventPayload.self, from: Data(topicUpdatedJSON.utf8))
        let topicDTO = try XCTUnwrap(try topicPayload.event() as? ChannelTopicUpdatedEventDTO)
        var surfacedTopicEvent: ChannelTopicUpdatedEvent?
        try h.db.writeAndWait { session in
            _ = EventDataProcessorMiddleware().handle(event: topicDTO, session: session)
            _ = ChannelTopicEventMiddleware().handle(event: topicDTO, session: session)
            surfacedTopicEvent = topicDTO.toDomainEvent(session: session) as? ChannelTopicUpdatedEvent
        }
        XCTAssertEqual(surfacedTopicEvent?.cid, gatedTopicCid)
        XCTAssertEqual(surfacedTopicEvent?.parentCid, parentCid)
        XCTAssertEqual(surfacedTopicEvent?.channel.e2eeInviteJoinMode, .welcome)
        XCTAssertEqual(surfacedTopicEvent?.channel.gate, true)
    }

    // MARK: - 2. Capabilities (`GET /v1/capabilities`)

    func testCapabilitiesDecodesE2eeInviteJoinModeAndFallsBackOn404OrMissing() throws {
        let fullJSON = #"{"api_version":1,"features":{"self_remove_implicit":true,"e2ee_invite_join_mode":true}}"#
        let full = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(fullJSON.utf8))
        XCTAssertTrue(full.features.selfRemoveImplicit)
        XCTAssertTrue(full.features.e2eeInviteJoinMode)

        let legacyJSON = #"{"api_version":1,"features":{"self_remove_implicit":true}}"#
        let legacy = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.features.selfRemoveImplicit)
        XCTAssertFalse(legacy.features.e2eeInviteJoinMode)

        let cache = ServerCapabilitiesCache()
        var fetchCount = 0
        let exp1 = expectation(description: "404 fallback")
        cache.get(fetch: { done in
            fetchCount += 1
            done(.failure(ErmisApiError(type: .unknown, statusCode: 404, message: "not found")))
        }, completion: { caps in
            XCTAssertFalse(caps.features.e2eeInviteJoinMode)
            XCTAssertFalse(caps.features.selfRemoveImplicit)
            exp1.fulfill()
        })
        wait(for: [exp1], timeout: 2)

        let exp2 = expectation(description: "404 cached")
        cache.get(fetch: { _ in
            fetchCount += 1
        }, completion: { caps in
            XCTAssertFalse(caps.features.e2eeInviteJoinMode)
            exp2.fulfill()
        })
        wait(for: [exp2], timeout: 2)
        XCTAssertEqual(fetchCount, 1, "Permanent 404 must be cached and not refetched")
    }

    // MARK: - 3. Create E2EE Channel & Gated Topic

    func testPlaintextChannelAndNonGatedTopicNeverSendInviteJoinMode() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let teamCid = try ChannelId(cid: "team:\(proj):plain-team")
        let topicCid = try ChannelId(cid: "topic:\(proj):plain-topic")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }

        // Plaintext team with explicitly populated mode MUST strip `e2ee_invite_join_mode` on wire.
        let plainDetail = ChannelEditDetailPayload(
            cid: teamCid, name: "Plain", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil,
            e2eeInviteJoinMode: .externalJoin
        )
        let plainQuery = ChannelQuery(channelPayload: plainDetail, projectId: proj, mlsEnabled: false)
        let expPlain = expectation(description: "create plaintext team")
        h.updater.update(channelQuery: plainQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Unexpected error: \(err)") }
            expPlain.fulfill()
        }
        wait(for: [expPlain], timeout: 5)

        let teamData = try XCTUnwrap(h.api.createChannelRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertNil(teamData["e2ee_invite_join_mode"], "Plaintext channel create MUST NEVER send e2ee_invite_join_mode")

        // Non-gated topic on E2EE parent MUST NEVER send `e2ee_invite_join_mode` or fetch KPs.
        let nonGatedDetail = ChannelEditDetailPayload(
            cid: topicCid, name: "General Topic", description: nil, imageURL: nil, isPublic: true,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil,
            gate: false, e2eeInviteJoinMode: .externalJoin
        )
        let nonGatedQuery = ChannelQuery(channelPayload: nonGatedDetail, projectId: proj, parentCid: teamCid, mlsEnabled: true)
        let expTopic = expectation(description: "create non-gated topic")
        h.updater.update(channelQuery: nonGatedQuery, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Unexpected error: \(err)") }
            expTopic.fulfill()
        }
        wait(for: [expTopic], timeout: 5)

        let topicData = try XCTUnwrap(h.api.createTopicRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertNil(topicData["e2ee_invite_join_mode"], "Non-gated topic create MUST NEVER send e2ee_invite_join_mode")
        XCTAssertTrue(h.api.consumeBatchBodies.isEmpty)
    }

    func testCreateTeamExternalJoinSoloOmitsWelcomeAndFetchesOnlyOwnDevicesKP() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let teamCid = try ChannelId(cid: "team:\(proj):e2ee-ext-solo")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.consumeBatchHandler = { _, cb in
            let empty = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
            cb(.success(empty))
        }

        let detail = ChannelEditDetailPayload(
            cid: teamCid, name: "Secret Team", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob", "carol"], invites: [], coolDownDuration: nil, filterWords: nil
        )
        let query = ChannelQuery(channelPayload: detail, projectId: proj, mlsEnabled: true)

        let exp = expectation(description: "create external_join solo team")
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Create failed: \(err)") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 10)

        // MUST fetch ONLY purpose: "own_devices" for ["alice"], NEVER bob or carol!
        XCTAssertEqual(h.api.consumeBatchBodies.count, 1)
        XCTAssertEqual(h.api.consumeBatchBodies.first?.purpose, .ownDevices)
        XCTAssertEqual(h.api.consumeBatchBodies.first?.userIds, ["alice"])

        let sentData = try XCTUnwrap(h.api.createChannelRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(sentData["e2ee_invite_join_mode"] as? String, "external_join")
        XCTAssertNil(sentData["welcome"], "Solo external_join bootstrap MUST omit welcome")
        XCTAssertNil(sentData["welcome_target_user_ids"], "Solo external_join bootstrap MUST omit welcome_target_user_ids")
        XCTAssertNotNil(sentData["group_info"])
        XCTAssertNotNil(sentData["ratchet_tree"])
    }

    func testCreateTeamExternalJoinWithCreatorSiblingDeviceIncludesWelcomeOnlyForSelf() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let teamCid = try ChannelId(cid: "team:\(proj):e2ee-ext-sibling")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }
        let sibling = try makeSiblingKeyPackageBytes(userId: "alice")
        defer { sibling.cleanup() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.consumeBatchHandler = { body, cb in
            XCTAssertEqual(body.purpose, .ownDevices)
            XCTAssertEqual(body.userIds, ["alice"])
            let b64 = Data(sibling.bytes).base64EncodedString()
            let json = #"{"members":[{"user_id":"alice","key_packages":[{"device_id":"alice-ipad","key_package":"\#(b64)"}]}],"outcomes":[]}"#
            let decoded = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(json.utf8))
            cb(.success(decoded))
        }

        let detail = ChannelEditDetailPayload(
            cid: teamCid, name: "Multi-Device Team", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil
        )
        let query = ChannelQuery(channelPayload: detail, projectId: proj, mlsEnabled: true)

        let exp = expectation(description: "create external_join with creator sibling device")
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Create failed: \(err)") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 10)

        let sentData = try XCTUnwrap(h.api.createChannelRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(sentData["e2ee_invite_join_mode"] as? String, "external_join")
        XCTAssertNotNil(sentData["welcome"], "Creator with sibling device KP MUST emit Welcome for sibling device (#21)")
        XCTAssertEqual(sentData["welcome_target_user_ids"] as? [String], ["alice"])
    }

    func testCreateGatedTopicExternalJoinSoloSucceedsOmittingWelcome() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let parentCid = try ChannelId(cid: "team:\(proj):parent-gt")
        let topicCid = try ChannelId(cid: "topic:\(proj):gated-ext-solo")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.consumeBatchHandler = { _, cb in
            let empty = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
            cb(.success(empty))
        }

        let detail = ChannelEditDetailPayload(
            cid: topicCid, name: "Gated Topic", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil, gate: true
        )
        let query = ChannelQuery(channelPayload: detail, projectId: proj, parentCid: parentCid, mlsEnabled: true)

        let exp = expectation(description: "create gated topic external_join solo")
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Gated topic solo external_join should succeed: \(err)") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 10)

        XCTAssertEqual(h.api.consumeBatchBodies.count, 1)
        XCTAssertEqual(h.api.consumeBatchBodies.first?.purpose, .ownDevices)
        XCTAssertEqual(h.api.consumeBatchBodies.first?.userIds, ["alice"])

        let sentData = try XCTUnwrap(h.api.createTopicRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(sentData["gate"] as? Bool, true)
        XCTAssertEqual(sentData["e2ee_invite_join_mode"] as? String, "external_join")
        XCTAssertNil(sentData["welcome"])
        XCTAssertNil(sentData["welcome_target_user_ids"])
    }

    func testCreateDmDefaultsToWelcomeAndFetchesPeerKP() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }
        let bob = try makeSiblingKeyPackageBytes(userId: "bob")
        defer { bob.cleanup() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.consumeBatchHandler = { body, cb in
            XCTAssertEqual(body.purpose, .createDm)
            XCTAssertTrue(body.userIds.contains("bob"))
            let b64 = Data(bob.bytes).base64EncodedString()
            let json = #"{"members":[{"user_id":"bob","key_packages":[{"device_id":"bob-dev","key_package":"\#(b64)"}]}],"outcomes":[]}"#
            let decoded = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(json.utf8))
            cb(.success(decoded))
        }

        let detail = ChannelEditDetailPayload(
            type: .messaging, name: nil, description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: []
        )
        let query = ChannelQuery(channelPayload: detail, projectId: proj, mlsEnabled: true)

        let exp = expectation(description: "create DM default welcome")
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("DM create failed: \(err)") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 10)

        let sentData = try XCTUnwrap(h.api.createChannelRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(sentData["e2ee_invite_join_mode"] as? String, "welcome")
        XCTAssertNotNil(sentData["welcome"])
    }

    // MARK: - 4. Add Members (`addMembers`)

    func testAddMembersExternalJoinSkipsPeerKpFetchAndOmitsMlsFields() throws {
        let proj = "33333333-3333-3333-3333-333333333333"
        let teamCid = try ChannelId(cid: "team:\(proj):add-ext")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.updateChannelQueryHandler = { q, cb in
            cb(.success(B04MockAPIClient.makeChannelPayload(
                cid: q.cid!,
                mlsEnabled: true,
                inviteJoinMode: .externalJoin,
                members: [("alice", "owner")]
            )))
        }

        let exp = expectation(description: "addMembers external_join")
        h.updater.addMembers(currentUserId: "alice", cid: teamCid, isMlsEnabled: true, userIds: ["bob"]) { error in
            XCTAssertNil(error)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertEqual(h.api.consumeBatchBodies.count, 0, "external_join addMembers MUST NOT fetch peer KeyPackages")
        let req = try XCTUnwrap(h.api.channelUpdateRequests.first)
        XCTAssertFalse(req.needDeviceId, "Membership-only add_members does not require X-Device-ID")
        XCTAssertEqual(req.bodyJSON["add_members"] as? [String], ["bob"])
        XCTAssertNil(req.bodyJSON["commit"])
        XCTAssertNil(req.bodyJSON["welcome"])
        XCTAssertNil(req.bodyJSON["ratchet_tree"])
        XCTAssertNil(req.bodyJSON["epoch"])
        XCTAssertNil(req.bodyJSON["group_info"])
        XCTAssertNil(req.bodyJSON["welcome_target_user_ids"])
    }

    func testAddMembersWelcomeModeFetchesAddMembersKpAndFallsBackSafelyOnZeroKPs() throws {
        let proj = "33333333-3333-3333-3333-333333333333"
        let teamCid = try ChannelId(cid: "team:\(proj):add-welcome-0kp")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.updateChannelQueryHandler = { q, cb in
            cb(.success(B04MockAPIClient.makeChannelPayload(
                cid: q.cid!,
                mlsEnabled: true,
                inviteJoinMode: .welcome,
                members: [("alice", "owner")]
            )))
        }
        h.api.consumeBatchHandler = { _, cb in
            let empty = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
            cb(.success(empty))
        }

        let exp = expectation(description: "addMembers welcome 0-KP fallback")
        h.updater.addMembers(currentUserId: "alice", cid: teamCid, isMlsEnabled: true, userIds: ["bob"]) { error in
            XCTAssertNil(error, "0-KP fallback MUST succeed without throwing")
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertEqual(h.api.consumeBatchBodies.count, 1)
        XCTAssertEqual(h.api.consumeBatchBodies.first?.purpose, .addMembers)
        let req = try XCTUnwrap(h.api.channelUpdateRequests.first)
        XCTAssertEqual(req.bodyJSON["add_members"] as? [String], ["bob"])
        XCTAssertNil(req.bodyJSON["commit"])
        XCTAssertNil(req.bodyJSON["welcome"])
    }

    func testAddMembersExternalJoinWithNoPendingTrueStillFetchesAddMembersKP() throws {
        let proj = "33333333-3333-3333-3333-333333333333"
        let teamCid = try ChannelId(cid: "team:\(proj):add-nopending")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.updateChannelQueryHandler = { q, cb in
            cb(.success(B04MockAPIClient.makeChannelPayload(
                cid: q.cid!,
                mlsEnabled: true,
                inviteJoinMode: .externalJoin,
                members: [("alice", "owner")]
            )))
        }
        h.api.consumeBatchHandler = { _, cb in
            let empty = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
            cb(.success(empty))
        }

        let exp = expectation(description: "addMembers noPending=true")
        h.updater.addMembers(currentUserId: "alice", cid: teamCid, isMlsEnabled: true, userIds: ["bob"], noPending: true) { error in
            XCTAssertNil(error)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertEqual(h.api.consumeBatchBodies.count, 1)
        XCTAssertEqual(h.api.consumeBatchBodies.first?.purpose, .addMembers)
        let req = try XCTUnwrap(h.api.channelUpdateRequests.first)
        XCTAssertEqual(req.bodyJSON["no_pending"] as? Bool, true)
    }

    // MARK: - 5. Accept Invite (`acceptInvite`)

    func testAcceptInviteResponseBodyDecodesFullLegacyEmptyObjectAndEmptyBody() throws {
        let decoder = DefaultRequestDecoder()
        let url = URL(string: "https://bellboy.test/invites/team/ch1/accept")!
        func resp(_ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        }

        // 1) Full B04 Bellboy payload
        let fullJSON = #"""
        {
          "channel": {
            "id": "11111111-1111-1111-1111-111111111111:ch1",
            "type": "team",
            "cid": "team:11111111-1111-1111-1111-111111111111:ch1",
            "mls_enabled": true,
            "mls_epoch": 5,
            "e2ee_invite_join_mode": "external_join",
            "e2ee": {
              "cid": "team:11111111-1111-1111-1111-111111111111:ch1",
              "group_generation": 2,
              "epoch": 5,
              "group_info": {"status": "ready", "ready": true, "epoch": 5}
            },
            "created_at": "2026-12-30T00:00:00.000Z",
            "updated_at": "2026-12-30T00:00:00.000Z",
            "member_count": 3
          },
          "group_generation": 2
        }
        """#
        let decodedFull: AcceptInviteResponseBody = try decoder.decodeRequestResponse(
            data: Data(fullJSON.utf8),
            response: resp(200),
            error: nil
        )
        XCTAssertEqual(decodedFull.channel?.mlsEnabled, true)
        XCTAssertEqual(decodedFull.channel?.mlsEpoch, 5)
        XCTAssertEqual(decodedFull.channel?.e2eeInviteJoinMode, .externalJoin)
        XCTAssertEqual(decodedFull.channel?.e2ee?.groupGeneration, 2)
        XCTAssertEqual(decodedFull.groupGeneration, 2)
        XCTAssertEqual(decodedFull.effectiveGroupGeneration, 2)

        // 2) Legacy empty JSON object `{}`
        let decodedEmptyObj: AcceptInviteResponseBody = try decoder.decodeRequestResponse(
            data: Data("{}".utf8),
            response: resp(200),
            error: nil
        )
        XCTAssertNil(decodedEmptyObj.channel)
        XCTAssertNil(decodedEmptyObj.groupGeneration)

        // 3) Legacy 0-byte empty body (HTTP 200 / 204)
        let decodedEmptyData: AcceptInviteResponseBody = try decoder.decodeRequestResponse(
            data: Data(),
            response: resp(200),
            error: nil
        )
        XCTAssertNil(decodedEmptyData.channel)
        XCTAssertNil(decodedEmptyData.groupGeneration)

        // 4) Legacy `null` body
        let decodedNull: AcceptInviteResponseBody = try decoder.decodeRequestResponse(
            data: Data("null".utf8),
            response: resp(200),
            error: nil
        )
        XCTAssertNil(decodedNull.channel)
        XCTAssertNil(decodedNull.groupGeneration)
    }

    func testAcceptInvitePersistsChannelMetadataAndAuthoritativeGeneration() throws {
        let proj = "44444444-4444-4444-4444-444444444444"
        let teamCid = try ChannelId(cid: "team:\(proj):accept-persist")
        let h = try makeHarness(userId: "bob")
        defer { h.tearDown() }

        let acceptPayloadJSON = #"""
        {
          "channel": {
            "id": "\#(teamCid.id)",
            "type": "team",
            "cid": "\#(teamCid.rawValue)",
            "mls_enabled": true,
            "mls_epoch": 7,
            "e2ee_invite_join_mode": "external_join",
            "e2ee": {
              "cid": "\#(teamCid.rawValue)",
              "group_generation": 3,
              "epoch": 7,
              "group_info": {"status": "ready", "ready": true, "epoch": 7}
            },
            "members": [
              {
                "user_id": "bob",
                "channel_role": "member",
                "user": {"id": "bob", "name": "Bob"},
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:05:00.000Z"
              }
            ],
            "created_at": "2026-12-30T00:00:00.000Z",
            "updated_at": "2026-12-30T00:05:00.000Z",
            "member_count": 2
          },
          "group_generation": 3
        }
        """#
        let acceptResp = try JSONDecoder.default.decode(AcceptInviteResponseBody.self, from: Data(acceptPayloadJSON.utf8))
        h.api.acceptInviteHandler = { _, cb in cb(.success(acceptResp)) }
        // Hold membership refresh query so we can assert Core Data state written directly by acceptInvite!
        h.api.updateChannelQueryHandler = { _, _ in }

        let exp = expectation(description: "acceptInvite persists channel")
        h.updater.acceptInvite(cid: teamCid) { error in
            XCTAssertNil(error)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        h.db.viewContext.performAndWait {
            let dto = ChannelDTO.load(cid: teamCid, context: h.db.viewContext)
            XCTAssertNotNil(dto)
            XCTAssertEqual(dto?.mlsEnabled, true)
            XCTAssertEqual(dto?.mlsEpoch, 7)
            XCTAssertEqual(dto?.e2eeInviteJoinMode, .externalJoin)
            XCTAssertEqual(dto?.mlsGroupGeneration?.uint64Value, 3)
            XCTAssertEqual(dto?.membership?.channelRoleRaw, MemberRole.member.rawValue)
        }
        XCTAssertEqual(h.repo.authoritativeGroupGeneration(for: teamCid.rawValue), 3)
    }

    func testAcceptInviteWelcomeFirstJoinsViaWelcomeEvenIfChannelLaterToggledToExternalJoin() throws {
        let proj = "44444444-4444-4444-4444-444444444444"
        let teamCid = try ChannelId(cid: "team:\(proj):nonretro-welcome")
        let bobHarness = try makeHarness(userId: "bob", pregenerateKeyPackageCount: 1)
        defer { bobHarness.tearDown() }
        let alice = try makeStandaloneMlsClient(userId: "alice")
        defer { alice.cleanup() }

        // Alice creates an MLS group including Bob's KeyPackage (simulating a `welcome`-mode invite at epoch 1, gen 0).
        let bobKpData = try XCTUnwrap(bobHarness.pregeneratedKeyPackages.first)
        let bobKp = try KeyPackage.fromBytes(data: bobKpData)
        let aliceGroup = try alice.client.createGroup(with: teamCid.rawValue)
        let addBundle = try alice.client.addMember(to: aliceGroup, memberKeyPackages: [bobKp])
        try aliceGroup.mergePendingCommit(provider: try XCTUnwrap(alice.client.provider))
        let welcomeData = try XCTUnwrap(addBundle.welcome)
        let treeBytes = aliceGroup.exportRatchetTree().toBytes()

        // Seed CurrentUserDTO so E2eeMembershipRefreshCoordinator matches session.
        try bobHarness.db.writeAndWait { session in
            let current = NSEntityDescription.insertNewObject(forEntityName: "CurrentUserDTO", into: session as! NSManagedObjectContext) as! CurrentUserDTO
            let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: session as! NSManagedObjectContext) as! UserDTO
            user.id = "bob"
            user.projectId = proj
            user.isOnline = true
            user.teams = []
            current.users.insert(user)
        }

        // Later, Alice toggles channel to `external_join` — AcceptInviteResponseBody reports `external_join`, gen 0!
        let channelDetailPayload = B04MockAPIClient.makeChannelPayload(
            cid: teamCid,
            mlsEnabled: true,
            mlsEpoch: 1,
            inviteJoinMode: .externalJoin,
            groupGeneration: 0,
            members: [("alice", "owner"), ("bob", "member")]
        )
        bobHarness.api.acceptInviteHandler = { _, cb in
            cb(.success(AcceptInviteResponseBody(channel: channelDetailPayload.channel, groupGeneration: 0)))
        }
        bobHarness.api.updateChannelQueryHandler = { _, cb in
            let withMembershipJSON = #"""
            {
              "channel": {
                "id": "\#(teamCid.id)",
                "type": "team",
                "cid": "\#(teamCid.rawValue)",
                "mls_enabled": true,
                "mls_epoch": 1,
                "e2ee_invite_join_mode": "external_join",
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:01:00.000Z",
                "member_count": 2
              },
              "membership": {
                "user_id": "bob",
                "channel_role": "member",
                "user": {"id": "bob", "name": "Bob"},
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:01:00.000Z"
              },
              "messages": [],
              "read": []
            }
            """#
            let decoded = try! JSONDecoder.default.decode(ChannelPayload.self, from: Data(withMembershipJSON.utf8))
            cb(.success(decoded))
        }
        var welcomeServed = false
        bobHarness.api.scopeSyncHandler = { _, cb in
            if welcomeServed {
                let empty = try! JSONDecoder.default.decode(
                    E2eSyncPayload.self,
                    from: Data(#"{"channels":{"\#(teamCid.rawValue)":{"events":[],"has_more":false}}}"#.utf8)
                )
                cb(.success(empty))
                return
            }
            welcomeServed = true
            let syncJSON = #"""
            {
              "channels": {
                "\#(teamCid.rawValue)": {
                  "events": [
                    {
                      "event_id": "01950000-0000-7000-8000-000000000001",
                      "type": "protocol",
                      "created_at": "2026-12-30T00:00:30.000Z",
                      "data": {
                        "type": "welcome",
                        "epoch": 1,
                        "group_generation": 0,
                        "welcome": "\#(welcomeData.base64EncodedString())",
                        "ratchet_tree": "\#(treeBytes.base64EncodedString())",
                        "target_user_ids": ["bob"],
                        "user": {"id": "alice", "name": "Alice"},
                        "created_at": "2026-12-30T00:00:30.000Z"
                      }
                    }
                  ],
                  "has_more": false
                }
              }
            }
            """#
            let decoded = try! JSONDecoder.default.decode(E2eSyncPayload.self, from: Data(syncJSON.utf8))
            cb(.success(decoded))
        }

        let acceptDone = expectation(description: "acceptInvite completed")
        bobHarness.updater.acceptInvite(cid: teamCid) { error in
            XCTAssertNil(error)
            acceptDone.fulfill()
        }
        wait(for: [acceptDone], timeout: 5)

        let groupJoined = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            bobHarness.client.isGroupLoaded(cid: teamCid.rawValue)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [groupJoined], timeout: 10), .completed)
        XCTAssertEqual(try bobHarness.client.loadGroup(with: teamCid.rawValue).epoch(), 1)
        XCTAssertTrue(bobHarness.api.getGroupInfoCalls.isEmpty, "Valid matching Welcome MUST win without falling back to External Join")
        XCTAssertTrue(bobHarness.api.externalJoinCalls.isEmpty)
    }

    func testAcceptInviteFallsBackToExternalJoinWhenNoWelcomeExists() throws {
        let proj = "44444444-4444-4444-4444-444444444444"
        let teamCid = try ChannelId(cid: "team:\(proj):ext-fallback")
        let bobHarness = try makeHarness(userId: "bob")
        defer { bobHarness.tearDown() }
        let alice = try makeStandaloneMlsClient(userId: "alice")
        defer { alice.cleanup() }

        // Alice creates a solo epoch-1 group (simulating an `external_join` invite with ZERO Welcome for Bob).
        let aliceGroup = try alice.client.createGroup(with: teamCid.rawValue)
        let selfUpd = try alice.client.selfUpdate(in: aliceGroup)
        try aliceGroup.mergePendingCommit(provider: try XCTUnwrap(alice.client.provider))
        let groupInfoBytes = try XCTUnwrap(selfUpd.groupInfo)

        try bobHarness.db.writeAndWait { session in
            let current = NSEntityDescription.insertNewObject(forEntityName: "CurrentUserDTO", into: session as! NSManagedObjectContext) as! CurrentUserDTO
            let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: session as! NSManagedObjectContext) as! UserDTO
            user.id = "bob"
            user.projectId = proj
            user.isOnline = true
            user.teams = []
            current.users.insert(user)
        }

        let acceptChannel = B04MockAPIClient.makeChannelPayload(
            cid: teamCid,
            mlsEnabled: true,
            mlsEpoch: 1,
            inviteJoinMode: .externalJoin,
            groupGeneration: 0,
            members: [("alice", "owner"), ("bob", "member")]
        )
        bobHarness.api.acceptInviteHandler = { _, cb in
            cb(.success(AcceptInviteResponseBody(channel: acceptChannel.channel, groupGeneration: 0)))
        }
        bobHarness.api.updateChannelQueryHandler = { _, cb in
            let withMembershipJSON = #"""
            {
              "channel": {
                "id": "\#(teamCid.id)",
                "type": "team",
                "cid": "\#(teamCid.rawValue)",
                "mls_enabled": true,
                "mls_epoch": 1,
                "e2ee_invite_join_mode": "external_join",
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:01:00.000Z",
                "member_count": 2
              },
              "membership": {
                "user_id": "bob",
                "channel_role": "member",
                "user": {"id": "bob", "name": "Bob"},
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:01:00.000Z"
              },
              "messages": [],
              "read": []
            }
            """#
            let decoded = try! JSONDecoder.default.decode(ChannelPayload.self, from: Data(withMembershipJSON.utf8))
            cb(.success(decoded))
        }
        bobHarness.api.scopeSyncHandler = { _, cb in
            let empty = try! JSONDecoder.default.decode(
                E2eSyncPayload.self,
                from: Data(#"{"channels":{"\#(teamCid.rawValue)":{"events":[],"has_more":false}}}"#.utf8)
            )
            cb(.success(empty))
        }
        bobHarness.api.getGroupInfoHandler = { cid, cb in
            cb(.success(B04MockAPIClient.makeGroupInfoPayload(
                cid: cid,
                groupInfo: groupInfoBytes,
                epoch: 1,
                groupGeneration: 0,
                activeMemberRecovery: true
            )))
        }

        let acceptDone = expectation(description: "acceptInvite completed")
        bobHarness.updater.acceptInvite(cid: teamCid) { error in
            XCTAssertNil(error)
            acceptDone.fulfill()
        }
        wait(for: [acceptDone], timeout: 5)

        let externalJoinSubmitted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !bobHarness.api.externalJoinCalls.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [externalJoinSubmitted], timeout: 10), .completed)
        XCTAssertFalse(bobHarness.api.getGroupInfoCalls.isEmpty, "Missing Welcome MUST fall back to GET /group_info")
        XCTAssertEqual(bobHarness.api.externalJoinCalls.first?.cid, teamCid)
    }

    func testAcceptInviteSkipsStaleGenerationWelcomeAndFallsBackToExternalJoin() throws {
        let proj = "44444444-4444-4444-4444-444444444444"
        let teamCid = try ChannelId(cid: "team:\(proj):stale-gen-welcome")
        let bobHarness = try makeHarness(userId: "bob", pregenerateKeyPackageCount: 1)
        defer { bobHarness.tearDown() }
        let alice = try makeStandaloneMlsClient(userId: "alice")
        defer { alice.cleanup() }

        // Old generation-0 Welcome for Bob.
        let bobKpData = try XCTUnwrap(bobHarness.pregeneratedKeyPackages.first)
        let bobKp = try KeyPackage.fromBytes(data: bobKpData)
        let oldGroup = try alice.client.createGroup(with: teamCid.rawValue)
        let oldAdd = try alice.client.addMember(to: oldGroup, memberKeyPackages: [bobKp])
        try oldGroup.mergePendingCommit(provider: try XCTUnwrap(alice.client.provider))
        let staleWelcomeData = try XCTUnwrap(oldAdd.welcome)
        let staleTreeBytes = oldGroup.exportRatchetTree().toBytes()

        // New generation-2 group on another Alice instance for External Join.
        let aliceGen2 = try makeStandaloneMlsClient(userId: "alice")
        defer { aliceGen2.cleanup() }
        let gen2GroupId = Data("gen2-group-id-bytes".utf8)
        let gen2Group = try aliceGen2.client.createGroup(cid: teamCid.rawValue, generation: 2, groupId: gen2GroupId)
        let gen2Upd = try aliceGen2.client.selfUpdate(in: gen2Group)
        try gen2Group.mergePendingCommit(provider: try XCTUnwrap(aliceGen2.client.provider))
        let gen2GroupInfo = try XCTUnwrap(gen2Upd.groupInfo)

        try bobHarness.db.writeAndWait { session in
            let current = NSEntityDescription.insertNewObject(forEntityName: "CurrentUserDTO", into: session as! NSManagedObjectContext) as! CurrentUserDTO
            let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: session as! NSManagedObjectContext) as! UserDTO
            user.id = "bob"
            user.projectId = proj
            user.isOnline = true
            user.teams = []
            current.users.insert(user)
        }

        let acceptChannel = B04MockAPIClient.makeChannelPayload(
            cid: teamCid,
            mlsEnabled: true,
            mlsEpoch: 1,
            inviteJoinMode: .welcome,
            groupGeneration: 2,
            members: [("alice", "owner"), ("bob", "member")]
        )
        bobHarness.api.acceptInviteHandler = { _, cb in
            cb(.success(AcceptInviteResponseBody(channel: acceptChannel.channel, groupGeneration: 2)))
        }
        bobHarness.api.updateChannelQueryHandler = { _, cb in
            let json = #"""
            {
              "channel": {
                "id": "\#(teamCid.id)",
                "type": "team",
                "cid": "\#(teamCid.rawValue)",
                "mls_enabled": true,
                "mls_epoch": 1,
                "e2ee_invite_join_mode": "welcome",
                "e2ee": {
                  "cid": "\#(teamCid.rawValue)",
                  "group_generation": 2,
                  "epoch": 1
                },
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:01:00.000Z",
                "member_count": 2
              },
              "membership": {
                "user_id": "bob",
                "channel_role": "member",
                "user": {"id": "bob", "name": "Bob"},
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:01:00.000Z"
              },
              "messages": [],
              "read": []
            }
            """#
            cb(.success(try! JSONDecoder.default.decode(ChannelPayload.self, from: Data(json.utf8))))
        }
        bobHarness.api.mlsGenerationHandler = { _, cb in
            let json = #"""
            {
              "group_generation": 2,
              "group_id": "\#(gen2GroupId.base64EncodedString())",
              "current_epoch": 1,
              "membership_version": "mv-2",
              "state": "activated",
              "reason": "repair_won_race",
              "retryable": false,
              "capability": {
                "protocol_version": 1,
                "automatic_enabled": true,
                "repair_timeout_seconds": 900,
                "max_group_info_bytes": 65536,
                "max_ratchet_tree_bytes": 131072,
                "max_welcome_recipients": 100,
                "max_welcome_bytes": 131072
              }
            }
            """#
            cb(.success(try! JSONDecoder.default.decode(MlsGenerationStatePayload.self, from: Data(json.utf8))))
        }
        var staleWelcomeServed = false
        bobHarness.api.scopeSyncHandler = { _, cb in
            if staleWelcomeServed {
                let empty = try! JSONDecoder.default.decode(
                    E2eSyncPayload.self,
                    from: Data(#"{"channels":{"\#(teamCid.rawValue)":{"events":[],"has_more":false}}}"#.utf8)
                )
                cb(.success(empty))
                return
            }
            staleWelcomeServed = true
            let syncJSON = #"""
            {
              "channels": {
                "\#(teamCid.rawValue)": {
                  "events": [
                    {
                      "event_id": "01950000-0000-7000-8000-000000000002",
                      "type": "protocol",
                      "created_at": "2026-12-30T00:00:30.000Z",
                      "data": {
                        "type": "welcome",
                        "epoch": 1,
                        "group_generation": 0,
                        "welcome": "\#(staleWelcomeData.base64EncodedString())",
                        "ratchet_tree": "\#(staleTreeBytes.base64EncodedString())",
                        "target_user_ids": ["bob"],
                        "user": {"id": "alice", "name": "Alice"},
                        "created_at": "2026-12-30T00:00:30.000Z"
                      }
                    }
                  ],
                  "has_more": false
                }
              }
            }
            """#
            cb(.success(try! JSONDecoder.default.decode(E2eSyncPayload.self, from: Data(syncJSON.utf8))))
        }
        bobHarness.api.getGroupInfoHandler = { cid, cb in
            cb(.success(B04MockAPIClient.makeGroupInfoPayload(
                cid: cid,
                groupInfo: gen2GroupInfo,
                epoch: 1,
                groupGeneration: 2,
                groupId: gen2GroupId,
                activeMemberRecovery: true
            )))
        }

        let acceptDone = expectation(description: "acceptInvite completed")
        bobHarness.updater.acceptInvite(cid: teamCid) { error in
            XCTAssertNil(error)
            acceptDone.fulfill()
        }
        wait(for: [acceptDone], timeout: 5)

        let externalJoinSubmitted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !bobHarness.api.externalJoinCalls.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [externalJoinSubmitted], timeout: 10), .completed)
        XCTAssertEqual(bobHarness.api.externalJoinCalls.first?.body.groupGeneration, 2)
    }

    // MARK: - 6. Visibility Policy Helper & Settings Update Guards

    func testVisibilityPolicyStrictMatrix() {
        // Allowed cases: E2EE Team, E2EE DM, E2EE Gated Topic for Owner/Moder when capability enabled.
        XCTAssertTrue(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .team, gate: false, callerRole: .owner, serverCapabilityEnabled: true
        ))
        XCTAssertTrue(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .team, gate: false, callerRole: .moderator, serverCapabilityEnabled: true
        ))
        XCTAssertTrue(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .messaging, gate: false, callerRole: .owner, serverCapabilityEnabled: true
        ))
        XCTAssertTrue(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .topic, gate: true, callerRole: .owner, serverCapabilityEnabled: true
        ))
        XCTAssertTrue(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .topic, gate: true, callerRole: .moderator, serverCapabilityEnabled: true
        ))

        // STRICTLY HIDDEN on plaintext channels:
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: false, channelType: .team, gate: false, callerRole: .owner, serverCapabilityEnabled: true
        ))
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: false, channelType: .messaging, gate: false, callerRole: .owner, serverCapabilityEnabled: true
        ))
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: false, channelType: .topic, gate: true, callerRole: .owner, serverCapabilityEnabled: true
        ))

        // STRICTLY HIDDEN on non-gated topics (even when mlsEnabled == true):
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .topic, gate: false, callerRole: .owner, serverCapabilityEnabled: true
        ))
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .topic, gate: false, callerRole: .moderator, serverCapabilityEnabled: true
        ))

        // STRICTLY HIDDEN for non-Owner/Moder roles, banned/restricted callers, and legacy server capability:
        for role in [MemberRole.member, .pending, .rejected, .skipped, .admin] {
            XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
                mlsEnabled: true, channelType: .team, gate: false, callerRole: role, serverCapabilityEnabled: true
            ), "Role \(role.rawValue) MUST NOT manage e2ee_invite_join_mode")
        }
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .team, gate: false, callerRole: .owner, isCallerBanned: true, serverCapabilityEnabled: true
        ))
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .team, gate: false, callerRole: .moderator, isCallerRestricted: true, serverCapabilityEnabled: true
        ))
        XCTAssertFalse(E2eeInviteJoinModePolicy.canManageInviteJoinMode(
            mlsEnabled: true, channelType: .team, gate: false, callerRole: .owner, serverCapabilityEnabled: false
        ))
    }

    func testUpdateChannelAndGatedTopicSettingsWireGuardsAndPersistence() throws {
        let proj = "55555555-5555-5555-5555-555555555555"
        let plainTeamCid = try ChannelId(cid: "team:\(proj):plain-upd")
        let e2eeTeamCid = try ChannelId(cid: "team:\(proj):e2ee-upd")
        let nonGatedTopicCid = try ChannelId(cid: "topic:\(proj):nongated-upd")
        let gatedTopicCid = try ChannelId(cid: "topic:\(proj):gated-upd")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        try h.db.writeAndWait { session in
            _ = try session.saveChannel(
                payload: B04MockAPIClient.makeChannelPayload(cid: plainTeamCid, mlsEnabled: false),
                query: nil, cache: nil
            )
            _ = try session.saveChannel(
                payload: B04MockAPIClient.makeChannelPayload(cid: e2eeTeamCid, mlsEnabled: true, inviteJoinMode: .externalJoin),
                query: nil, cache: nil
            )
            _ = try session.saveChannel(
                payload: B04MockAPIClient.makeChannelPayload(cid: nonGatedTopicCid, parentCid: e2eeTeamCid, mlsEnabled: true, gate: false, inviteJoinMode: .externalJoin),
                query: nil, cache: nil
            )
            _ = try session.saveChannel(
                payload: B04MockAPIClient.makeChannelPayload(cid: gatedTopicCid, parentCid: e2eeTeamCid, mlsEnabled: true, gate: true, inviteJoinMode: .externalJoin),
                query: nil, cache: nil
            )
        }

        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }

        // 1) Plaintext team update rejected without hitting network.
        let expPlain = expectation(description: "plaintext update rejected")
        let plainPayload = ChannelEditDetailPayload(
            cid: plainTeamCid, name: nil, description: nil, imageURL: nil, isPublic: nil,
            saveMessage: nil, members: [], invites: [], coolDownDuration: nil, filterWords: nil,
            e2eeInviteJoinMode: .welcome
        )
        h.updater.updateChannel(channelPayload: plainPayload) { err in
            XCTAssertNotNil(err)
            expPlain.fulfill()
        }
        wait(for: [expPlain], timeout: 5)
        XCTAssertTrue(h.api.channelDetailUpdateRequests.isEmpty)

        // 2) E2EE team update succeeds and persists `.welcome` into Core Data.
        let expTeam = expectation(description: "e2ee team update succeeds")
        let e2eePayload = ChannelEditDetailPayload(
            cid: e2eeTeamCid, name: nil, description: nil, imageURL: nil, isPublic: nil,
            saveMessage: nil, members: [], invites: [], coolDownDuration: nil, filterWords: nil,
            e2eeInviteJoinMode: .welcome
        )
        h.updater.updateChannel(channelPayload: e2eePayload) { err in
            XCTAssertNil(err)
            expTeam.fulfill()
        }
        wait(for: [expTeam], timeout: 5)
        let teamData = try XCTUnwrap(h.api.channelDetailUpdateRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(teamData["e2ee_invite_join_mode"] as? String, "welcome")
        h.db.viewContext.performAndWait {
            XCTAssertEqual(ChannelDTO.load(cid: e2eeTeamCid, context: h.db.viewContext)?.e2eeInviteJoinMode, .welcome)
        }

        // 3) Non-gated topic edit rejected without hitting network.
        let expNonGated = expectation(description: "non-gated topic edit rejected")
        let nonGatedEdit = ChannelEditDetailPayload(
            cid: e2eeTeamCid, name: nil, description: nil, imageURL: nil, isPublic: nil,
            saveMessage: nil, members: [], invites: [], coolDownDuration: nil, filterWords: nil,
            e2eeInviteJoinMode: .welcome
        )
        h.updater.addTopic(
            isUpdate: true,
            ChannelQuery(channelPayload: nonGatedEdit, projectId: proj, parentCid: e2eeTeamCid, topicCid: nonGatedTopicCid)
        ) { err in
            XCTAssertNotNil(err)
            expNonGated.fulfill()
        }
        wait(for: [expNonGated], timeout: 5)
        XCTAssertTrue(h.api.editTopicRequests.isEmpty)

        // 4) Gated topic edit succeeds and persists `.welcome` into Core Data.
        let expGated = expectation(description: "gated topic edit succeeds")
        let gatedEdit = ChannelEditDetailPayload(
            cid: e2eeTeamCid, name: nil, description: nil, imageURL: nil, isPublic: nil,
            saveMessage: nil, members: [], invites: [], coolDownDuration: nil, filterWords: nil,
            e2eeInviteJoinMode: .welcome
        )
        h.updater.addTopic(
            isUpdate: true,
            ChannelQuery(channelPayload: gatedEdit, projectId: proj, parentCid: e2eeTeamCid, topicCid: gatedTopicCid)
        ) { err in
            XCTAssertNil(err)
            expGated.fulfill()
        }
        wait(for: [expGated], timeout: 5)
        let gatedData = try XCTUnwrap(h.api.editTopicRequests.first?.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(gatedData["e2ee_invite_join_mode"] as? String, "welcome")
        h.db.viewContext.performAndWait {
            XCTAssertEqual(ChannelDTO.load(cid: gatedTopicCid, context: h.db.viewContext)?.e2eeInviteJoinMode, .welcome)
        }
    }

    /// Regression test for the Swift 6.4 DI partial-box `swift_deallocUninitializedObject`
    /// use-after-free crash when creating an E2EE channel over real async network callbacks
    /// (capabilities + consumeKeyPackagesBatch completing AFTER `ChannelUpdater.update(...)` returns).
    func testCreateTeamAsyncNetworkCallbacksPreserveCidWithoutUseAfterFree() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        // 1) Cached-sync capabilities + async consumeKeyPackagesBatch (exact iPhone CreateGroup flow)
        let teamCid1 = try ChannelId(cid: "team:\(proj):e2ee-async-ext-\(UUID().uuidString.lowercased())")
        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
        }
        h.api.consumeBatchHandler = { _, cb in
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) {
                let empty = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
                cb(.success(empty))
            }
        }
        h.api.createChannelHandler = { q, cb in
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
                let resolvedCid = q.channelPayload?.cid ?? q.cid!
                cb(.success(B04MockAPIClient.makeChannelPayload(
                    cid: resolvedCid,
                    mlsEnabled: true,
                    inviteJoinMode: q.channelPayload?.e2eeInviteJoinMode
                )))
            }
        }
        h.api.getGroupInfoHandler = { cid, cb in
            let gi = h.api.lastSubmittedGroupInfo ?? Data([1, 2, 3])
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
                cb(.success(B04MockAPIClient.makeGroupInfoPayload(cid: cid, groupInfo: gi, epoch: 1)))
            }
        }

        let detail1 = ChannelEditDetailPayload(
            cid: teamCid1, name: "Async Ext Team", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil,
            e2eeInviteJoinMode: .externalJoin
        )
        let query1 = ChannelQuery(channelPayload: detail1, projectId: proj, mlsEnabled: true)
        let exp1 = expectation(description: "async external_join team create")
        h.updater.update(channelQuery: query1, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Async external_join create failed: \(err)") }
            exp1.fulfill()
        }
        // Churn small heap allocations right after `update(...)` returns to expose any freed 32-byte box.
        let churn1 = (0..<256).map { _ in Data(repeating: 0, count: 32) }
        _ = churn1.count
        wait(for: [exp1], timeout: 10)
        XCTAssertEqual(h.api.createChannelRequests.last?.query.channelPayload?.cid, teamCid1)

        // 2) Fully async capabilities + async consumeKeyPackagesBatch in `.welcome` mode
        let teamCid2 = try ChannelId(cid: "team:\(proj):e2ee-async-wel-\(UUID().uuidString.lowercased())")
        let bobKp = try makeSiblingKeyPackageBytes(userId: "bob")
        defer { bobKp.cleanup() }
        h.api.capabilitiesHandler = { cb in
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.03) {
                cb(.success(ServerCapabilitiesPayload(features: .init(selfRemoveImplicit: true, e2eeInviteJoinMode: true))))
            }
        }
        h.api.consumeBatchHandler = { _, cb in
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) {
                let b64 = Data(bobKp.bytes).base64EncodedString()
                let json = #"{"members":[{"user_id":"bob","key_packages":[{"device_id":"bob-1","key_package":"\#(b64)"}]}],"outcomes":[]}"#
                let decoded = try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: Data(json.utf8))
                cb(.success(decoded))
            }
        }

        let detail2 = ChannelEditDetailPayload(
            cid: teamCid2, name: "Async Welcome Team", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil,
            e2eeInviteJoinMode: .welcome
        )
        let query2 = ChannelQuery(channelPayload: detail2, projectId: proj, mlsEnabled: true)
        let exp2 = expectation(description: "async welcome team create")
        h.updater.update(channelQuery: query2, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res { XCTFail("Async welcome create failed: \(err)") }
            exp2.fulfill()
        }
        let churn2 = (0..<256).map { _ in Data(repeating: 0, count: 32) }
        _ = churn2.count
        wait(for: [exp2], timeout: 10)
        XCTAssertEqual(h.api.createChannelRequests.last?.query.channelPayload?.cid, teamCid2)
    }
}
