//
// Copyright 2026 Ermis Inc.
//

import CoreData
import Foundation
import XCTest
import open_mls_ios
@testable import ErmisChat

final class B03MlsMembershipFixesTests: XCTestCase {

    // MARK: - Test Helpers

    private final class B03SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class StubConnectionProvider: ConnectionProviderDelegate {
        let token: Token
        let connectionId: String
        init(token: Token, connectionId: String = "conn-b03") {
            self.token = token
            self.connectionId = connectionId
        }
        func provideToken(timeout: TimeInterval, completion: @escaping (Result<Token, Error>) -> Void) {
            completion(.success(token))
        }
        func provideConnectionId(timeout: TimeInterval, completion: @escaping (Result<String, Error>) -> Void) {
            completion(.success(connectionId))
        }
    }

    private final class B03MockAPIClient: APIClient {
        let lock = NSLock()
        var capabilitiesCalls = 0
        var channelUpdateRequests: [(cid: String, needDeviceId: Bool, bodyJSON: [String: Any])] = []
        var consumeBatchBodies: [ConsumeKeyPackagesBatchRequestBody] = []
        var createTopicRequests: [(query: ChannelQuery, needDeviceId: Bool, bodyJSON: [String: Any])] = []
        var lastSubmittedGroupInfo: Data?

        var capabilitiesHandler: ((@escaping (Result<ServerCapabilitiesPayload, Error>) -> Void) -> Void)?
        var channelUpdateHandler: ((@escaping (Result<EmptyResponse, Error>) -> Void) -> Void)?
        var consumeBatchHandler: ((ConsumeKeyPackagesBatchRequestBody, @escaping (Result<ConsumeKeyPackagesPayload, Error>) -> Void) -> Void)?
        var createTopicHandler: ((ChannelQuery, @escaping (Result<ChannelPayload, Error>) -> Void) -> Void)?
        var getGroupInfoHandler: ((ChannelId, @escaping (Result<GroupInfoPayload, Error>) -> Void) -> Void)?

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
            case .createTopic:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad createTopic body")))
                    return
                }
                let encodedData = (try? JSONEncoder.ermis.encode(q)) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                createTopicRequests.append((query: q, needDeviceId: endpoint.needDeviceId, bodyJSON: json))
                if let gi = q.channelPayload?.groupInfo { lastSubmittedGroupInfo = Data(gi) }
                let handler = createTopicHandler
                lock.unlock()
                if let handler {
                    handler(q) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(Self.makeChannelPayload(cid: q.cid!, mlsEnabled: true) as! Response))
                }
            case .getGroupInfo(let cid):
                lock.lock()
                let handler = getGroupInfoHandler
                let gi = lastSubmittedGroupInfo ?? Data([1, 2, 3])
                lock.unlock()
                if let handler {
                    handler(cid) { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(Self.makeGroupInfoPayload(cid: cid, groupInfo: gi, epoch: 1) as! Response))
                }
            default:
                completion(.failure(ClientError.Unexpected("unmocked endpoint \(endpoint.path.value)")))
            }
        }

        static func makeChannelPayload(cid: ChannelId, mlsEnabled: Bool) -> ChannelPayload {
            let json = #"""
            {
              "channel": {
                "cid": "\#(cid.rawValue)",
                "id": "\#(cid.id)",
                "type": "\#(cid.type.rawValue)",
                "created_at": "2026-12-30T00:00:00.000Z",
                "updated_at": "2026-12-30T00:00:00.000Z",
                "member_count": 2,
                "mls_enabled": \#(mlsEnabled ? "true" : "false"),
                "mls_epoch": \#(mlsEnabled ? 1 : 0)
              },
              "messages": [],
              "read": [],
              "members": []
            }
            """#
            return try! JSONDecoder.default.decode(ChannelPayload.self, from: Data(json.utf8))
        }

        static func makeGroupInfoPayload(cid: ChannelId, groupInfo: Data, epoch: Int) -> GroupInfoPayload {
            let obj: [String: Any] = [
                "channel": [
                    "id": cid.id,
                    "type": cid.type.rawValue,
                    "cid": cid.rawValue,
                    "mls_enabled": true,
                    "created_at": "2026-12-30T00:00:00Z",
                    "updated_at": "2026-12-30T00:00:00Z"
                ],
                "group_info": groupInfo.base64EncodedString(),
                "epoch": epoch,
                "hash": "sha256-fixture",
                "is_stale": false,
                "group_generation": 0,
                "group_id": NSNull()
            ]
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
        let api: B03MockAPIClient
        let repo: E2eRepository
        let updater: ChannelUpdater

        func tearDown() {
            repo.reset()
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private func makeHarness(userId: String = "alice") throws -> Harness {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b03-ios-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "b03.ios.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: B03SecureStore())
        let client = MlsClient(storageFolderURL: dir, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: userId)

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
        let api = B03MockAPIClient(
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
            updater: updater
        )
    }

    private func makeTestJwt(userId: String, projectId: String) -> String {
        func base64Url(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object)
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = base64Url(["alg": "HS256", "typ": "JWT"])
        let payload = base64Url([
            "user_id": userId,
            "client_id": "test-client",
            "project_id": projectId,
            "chain_id": 1,
            "ermis": true,
            "exp": Int64((Date().timeIntervalSince1970 + 3600) * 1000)
        ])
        return "\(header).\(payload).sig"
    }

    // MARK: - 1. #7 GET /v1/capabilities Parsing, Caching, Fallback & Clear

    func testCapabilitiesEndpointDecodingCachingFallbackAndClear() throws {
        // Endpoint shape
        let ep: Endpoint<ServerCapabilitiesPayload> = .serverCapabilities()
        XCTAssertEqual(ep.path.value, "v1/capabilities")
        XCTAssertEqual(ep.method, .get)
        XCTAssertFalse(ep.needToken)
        XCTAssertFalse(ep.needDeviceId)
        XCTAssertFalse(ep.needConnectionId)

        // Decoding full response, false response, missing fields, and unknown fields
        let capsTrue = try JSONDecoder.default.decode(
            ServerCapabilitiesPayload.self,
            from: Data(#"{"api_version":1,"features":{"self_remove_implicit":true,"future_flag":123}}"#.utf8)
        )
        XCTAssertEqual(capsTrue.apiVersion, 1)
        XCTAssertTrue(capsTrue.features.selfRemoveImplicit)

        let capsFalse = try JSONDecoder.default.decode(
            ServerCapabilitiesPayload.self,
            from: Data(#"{"api_version":1,"features":{"self_remove_implicit":false}}"#.utf8)
        )
        XCTAssertFalse(capsFalse.features.selfRemoveImplicit)

        let capsMissingField = try JSONDecoder.default.decode(
            ServerCapabilitiesPayload.self,
            from: Data(#"{"api_version":1,"features":{}}"#.utf8)
        )
        XCTAssertFalse(capsMissingField.features.selfRemoveImplicit)

        let capsMissingFeatures = try JSONDecoder.default.decode(
            ServerCapabilitiesPayload.self,
            from: Data(#"{"api_version":2}"#.utf8)
        )
        XCTAssertEqual(capsMissingFeatures.apiVersion, 2)
        XCTAssertFalse(capsMissingFeatures.features.selfRemoveImplicit)

        let h = try makeHarness()
        defer { h.tearDown() }

        // 1) 200 OK caches across calls and coalesces concurrent requests
        var deferredFetch: ((Result<ServerCapabilitiesPayload, Error>) -> Void)?
        h.api.capabilitiesHandler = { cb in deferredFetch = cb }

        let exp1 = expectation(description: "coalesced 1")
        let exp2 = expectation(description: "coalesced 2")
        var r1: ServerCapabilitiesPayload?
        var r2: ServerCapabilitiesPayload?
        h.api.fetchServerCapabilities { r1 = $0; exp1.fulfill() }
        h.api.fetchServerCapabilities { r2 = $0; exp2.fulfill() }
        XCTAssertEqual(h.api.capabilitiesCalls, 1, "Concurrent capability lookups must coalesce into one request")
        deferredFetch?(.success(capsTrue))
        wait(for: [exp1, exp2], timeout: 5)
        XCTAssertEqual(r1, capsTrue)
        XCTAssertEqual(r2, capsTrue)

        let expCached = expectation(description: "cached hit")
        h.api.fetchServerCapabilities { caps in
            XCTAssertTrue(caps.features.selfRemoveImplicit)
            expCached.fulfill()
        }
        wait(for: [expCached], timeout: 5)
        XCTAssertEqual(h.api.capabilitiesCalls, 1, "Subsequent call must hit session cache")

        // 2) Clear on disconnect/reset invalidates cache and triggers a fresh lookup
        h.repo.reset()
        h.api.capabilitiesHandler = { cb in
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 404, message: "Not Found")))
        }
        let exp404First = expectation(description: "404 fallback")
        h.api.fetchServerCapabilities { caps in
            XCTAssertFalse(caps.features.selfRemoveImplicit)
            exp404First.fulfill()
        }
        wait(for: [exp404First], timeout: 5)
        XCTAssertEqual(h.api.capabilitiesCalls, 2)

        // 404 fallback is cached until disconnect/logout
        let exp404Cached = expectation(description: "404 cached")
        h.api.fetchServerCapabilities { caps in
            XCTAssertFalse(caps.features.selfRemoveImplicit)
            exp404Cached.fulfill()
        }
        wait(for: [exp404Cached], timeout: 5)
        XCTAssertEqual(h.api.capabilitiesCalls, 2)

        // 3) Transient network/decode errors fall back WITHOUT poisoning cache
        h.api.clearServerCapabilitiesCache()
        h.api.capabilitiesHandler = { cb in cb(.failure(URLError(.timedOut))) }
        let expNetErr = expectation(description: "network error fallback")
        h.api.fetchServerCapabilities { caps in
            XCTAssertFalse(caps.features.selfRemoveImplicit)
            expNetErr.fulfill()
        }
        wait(for: [expNetErr], timeout: 5)
        XCTAssertEqual(h.api.capabilitiesCalls, 3)

        // Next call after transient error recovers cleanly when server responds 200
        h.api.capabilitiesHandler = { cb in cb(.success(capsTrue)) }
        let expRecovered = expectation(description: "recovered after network error")
        h.api.fetchServerCapabilities { caps in
            XCTAssertTrue(caps.features.selfRemoveImplicit)
            expRecovered.fulfill()
        }
        wait(for: [expRecovered], timeout: 5)
        XCTAssertEqual(h.api.capabilitiesCalls, 4)

        // 4) Clearing cache while a request is in flight unblocks waiter with fallback and ignores stale completion
        h.api.clearServerCapabilitiesCache()
        var staleCallback: ((Result<ServerCapabilitiesPayload, Error>) -> Void)?
        h.api.capabilitiesHandler = { cb in staleCallback = cb }
        let expClearedInFlight = expectation(description: "in-flight cleared")
        h.api.fetchServerCapabilities { caps in
            XCTAssertFalse(caps.features.selfRemoveImplicit)
            expClearedInFlight.fulfill()
        }
        h.api.flushRequestsQueue()
        wait(for: [expClearedInFlight], timeout: 5)
        staleCallback?(.success(capsTrue)) // must not poison post-clear cache!

        h.api.capabilitiesHandler = { cb in cb(.success(capsFalse)) }
        let expPostClear = expectation(description: "fresh post-clear fetch")
        h.api.fetchServerCapabilities { caps in
            XCTAssertFalse(caps.features.selfRemoveImplicit)
            expPostClear.fulfill()
        }
        wait(for: [expPostClear], timeout: 5)
        XCTAssertEqual(h.api.capabilitiesCalls, 6)
    }

    // MARK: - 2. #7 Implicit SelfRemove JSON Encoding & ChannelUpdater Flow

    func testLeaveChannelRequestBodyEncodingAndSelfRemoveFallbackFlow() throws {
        // Pure JSON encoding verification
        let implicitNoReason = LeaveChannelRequestBody.implicitSelfRemove()
        let implicitNoReasonJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(implicitNoReason)) as? [String: Any]
        )
        XCTAssertEqual(implicitNoReasonJSON.count, 1)
        XCTAssertEqual(implicitNoReasonJSON["self_remove"] as? Bool, true)
        XCTAssertNil(implicitNoReasonJSON["remove_members"], "Implicit self-remove MUST omit remove_members")
        XCTAssertNil(implicitNoReasonJSON["reason"])

        let implicitWithReason = LeaveChannelRequestBody.implicitSelfRemove(reason: "  leaving project  ")
        let implicitReasonJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(implicitWithReason)) as? [String: Any]
        )
        XCTAssertEqual(implicitReasonJSON.count, 2)
        XCTAssertEqual(implicitReasonJSON["self_remove"] as? Bool, true)
        XCTAssertEqual(implicitReasonJSON["reason"] as? String, "leaving project")
        XCTAssertNil(implicitReasonJSON["remove_members"])

        let implicitBlankReason = LeaveChannelRequestBody.implicitSelfRemove(reason: "   \n ")
        let implicitBlankJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(implicitBlankReason)) as? [String: Any]
        )
        XCTAssertEqual(implicitBlankJSON.count, 1)
        XCTAssertEqual(implicitBlankJSON["self_remove"] as? Bool, true)
        XCTAssertNil(implicitBlankJSON["reason"])

        let legacyBody = LeaveChannelRequestBody(removeMembers: ["alice"], selfRemove: true)
        let legacyJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(legacyBody)) as? [String: Any]
        )
        XCTAssertEqual(legacyJSON["remove_members"] as? [String], ["alice"])
        XCTAssertEqual(legacyJSON["self_remove"] as? Bool, true)
        XCTAssertNil(legacyJSON["reason"])

        // End-to-end ChannelUpdater flow (MLS + non-MLS, capability true vs 404 fallback)
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }
        let proj = "11111111-1111-1111-1111-111111111111"
        let mlsCid = try ChannelId(cid: "team:\(proj):self-leave-mls")
        let stdCid = try ChannelId(cid: "team:\(proj):self-leave-std")

        // Create local MLS group via native Group API so we verify self-leave ACK deletes it
        let provider = try XCTUnwrap(h.client.provider)
        let identity = try XCTUnwrap(h.client.identity)
        let group = try Group.createWithCid(provider: provider, founder: identity, cid: mlsCid.rawValue)
        try group.saveState(provider: provider)
        XCTAssertTrue(h.client.isGroupLoaded(cid: mlsCid.rawValue))

        // 1) Server supports self_remove_implicit == true -> sends strictly {"self_remove": true} (+ optional reason)
        h.api.capabilitiesHandler = { cb in
            cb(.success(ServerCapabilitiesPayload(apiVersion: 1, features: .init(selfRemoveImplicit: true))))
        }
        let expMlsImplicit = expectation(description: "mls implicit self leave")
        h.updater.removeMembers(
            currentUserId: "alice",
            cid: mlsCid,
            isMlsEnabled: true,
            userIds: ["alice"],
            isSelfLeave: true,
            reason: "done here"
        ) { err in
            XCTAssertNil(err)
            expMlsImplicit.fulfill()
        }
        wait(for: [expMlsImplicit], timeout: 5)
        XCTAssertFalse(h.client.isGroupLoaded(cid: mlsCid.rawValue), "Self-leave ACK must delete local MLS group")
        XCTAssertEqual(h.api.channelUpdateRequests.count, 1)
        XCTAssertEqual(h.api.channelUpdateRequests[0].bodyJSON["self_remove"] as? Bool, true)
        XCTAssertEqual(h.api.channelUpdateRequests[0].bodyJSON["reason"] as? String, "done here")
        XCTAssertNil(h.api.channelUpdateRequests[0].bodyJSON["remove_members"], "Implicit self-remove must omit remove_members")

        // Non-MLS self-leave also uses cached implicit capability with 0 extra /v1/capabilities calls
        let expStdImplicit = expectation(description: "std implicit self leave")
        h.updater.removeMembers(
            currentUserId: "alice",
            cid: stdCid,
            isMlsEnabled: false,
            userIds: [],
            isSelfLeave: true
        ) { err in
            XCTAssertNil(err)
            expStdImplicit.fulfill()
        }
        wait(for: [expStdImplicit], timeout: 5)
        XCTAssertEqual(h.api.capabilitiesCalls, 1)
        XCTAssertEqual(h.api.channelUpdateRequests.count, 2)
        XCTAssertEqual(h.api.channelUpdateRequests[1].bodyJSON["self_remove"] as? Bool, true)
        XCTAssertNil(h.api.channelUpdateRequests[1].bodyJSON["remove_members"])

        // 2) After disconnect/clear, legacy server 404 falls back to {"remove_members": ["alice"], "self_remove": true}
        h.api.clearServerCapabilitiesCache()
        h.api.capabilitiesHandler = { cb in
            cb(.failure(ErmisApiError(type: .unknown, statusCode: 404, message: "Not Found")))
        }
        let expLegacyFallback = expectation(description: "legacy fallback self leave")
        h.updater.removeMembers(
            currentUserId: "alice",
            cid: stdCid,
            isMlsEnabled: false,
            userIds: [],
            isSelfLeave: true
        ) { err in
            XCTAssertNil(err)
            expLegacyFallback.fulfill()
        }
        wait(for: [expLegacyFallback], timeout: 5)
        XCTAssertEqual(h.api.channelUpdateRequests.count, 3)
        XCTAssertEqual(h.api.channelUpdateRequests[2].bodyJSON["remove_members"] as? [String], ["alice"])
        XCTAssertEqual(h.api.channelUpdateRequests[2].bodyJSON["self_remove"] as? Bool, true)
    }

    // MARK: - 3. #8 CommitEvictionRequestBody Parity & Endpoint Validation

    func testCommitEvictionRequestBodyDedupAndOptionalGenerationGroupIdParity() throws {
        let commitBytes = Data([0x01, 0x02, 0x03])
        let groupInfoBytes = Data([0x0a, 0x0b, 0x0c])
        let groupIdBytes = Data([0xde, 0xad, 0xbe, 0xef])

        // 1) Batch target_user_ids trimmed, blank-filtered, deduplicated & sorted; optional fields omitted when nil
        let minimal = CommitEvictionRequestBody(
            targetUserIds: ["  u2 ", "u1", "u1", "", "   ", "u2\n"],
            commit: commitBytes,
            groupInfo: groupInfoBytes,
            epoch: 3
        )
        XCTAssertEqual(minimal.targetUserIds, ["u1", "u2"])
        let minimalJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(minimal)) as? [String: Any]
        )
        XCTAssertEqual(minimalJSON["target_user_ids"] as? [String], ["u1", "u2"])
        XCTAssertEqual(minimalJSON["commit"] as? String, commitBytes.base64EncodedString())
        XCTAssertEqual(minimalJSON["group_info"] as? String, groupInfoBytes.base64EncodedString())
        XCTAssertEqual(minimalJSON["epoch"] as? Int, 3)
        XCTAssertNil(minimalJSON["group_generation"])
        XCTAssertNil(minimalJSON["group_id"])

        // 2) Optional group_generation (UInt64) & group_id (base64 String) encoded cleanly
        let withGenAndStringId = CommitEvictionRequestBody(
            targetUserIds: ["u3", "u1", "u3"],
            commit: commitBytes,
            groupInfo: groupInfoBytes,
            epoch: 4,
            groupGeneration: 2,
            groupId: "  \(groupIdBytes.base64EncodedString())  "
        )
        let genJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(withGenAndStringId)) as? [String: Any]
        )
        XCTAssertEqual(genJSON["target_user_ids"] as? [String], ["u1", "u3"])
        XCTAssertEqual(genJSON["group_generation"] as? UInt64, 2)
        XCTAssertEqual(genJSON["group_id"] as? String, groupIdBytes.base64EncodedString())

        // 3) Convenience Data initializer & blank group_id omission
        let withDataId = CommitEvictionRequestBody(
            targetUserIds: ["u1"],
            commit: commitBytes,
            groupInfo: groupInfoBytes,
            epoch: 5,
            groupGeneration: 0,
            groupIdData: groupIdBytes
        )
        let dataIdJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(withDataId)) as? [String: Any]
        )
        XCTAssertEqual(dataIdJSON["group_generation"] as? UInt64, 0)
        XCTAssertEqual(dataIdJSON["group_id"] as? String, groupIdBytes.base64EncodedString())

        let blankGroupId = CommitEvictionRequestBody(
            targetUserIds: ["u1"],
            commit: commitBytes,
            groupInfo: groupInfoBytes,
            epoch: 5,
            groupGeneration: 0,
            groupId: "   "
        )
        let blankJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder.ermis.encode(blankGroupId)) as? [String: Any]
        )
        XCTAssertEqual(blankJSON["group_generation"] as? UInt64, 0)
        XCTAssertNil(blankJSON["group_id"], "Blank group_id must be omitted")

        // Endpoint verification (`POST /v1/e2ee/channels/{type}/{id}/commit_eviction` + X-Device-ID)
        let cid = try ChannelId(cid: "team:22222222-2222-2222-2222-222222222222:evict-chan")
        let ep: Endpoint<EmptyResponse> = .commitEviction(cid: cid, body: withGenAndStringId)
        XCTAssertEqual(ep.path.value, "v1/e2ee/channels/team/22222222-2222-2222-2222-222222222222:evict-chan/commit_eviction")
        XCTAssertEqual(ep.method, .post)
        XCTAssertTrue(ep.needDeviceId)
    }

    // MARK: - 4. #8 Error Classification: epoch_stale vs Identity Mismatch

    func testEpochStaleVsIdentityMismatchErrorClassification() {
        let stale400 = ErmisApiError(
            type: .inputNotCorrect,
            statusCode: 400,
            message: "epoch_stale: expected 6, got 5"
        )
        XCTAssertTrue(E2eRepository.isMembershipEpochStale(stale400))
        XCTAssertFalse(E2eRepository.isDefiniteTerminalMembershipRejection(stale400, action: "remove"))
        XCTAssertFalse(E2eRepository.isDefiniteTerminalMembershipRejection(stale400, action: "add"))
        XCTAssertFalse(E2eRepository.isDefiniteTerminalMembershipRejection(stale400, action: "ban"))

        let stale409 = ClientError(
            with: ErmisApiError(type: .unknown, statusCode: 409, message: "epoch_stale: expected 7, got 5")
        )
        XCTAssertTrue(E2eRepository.isMembershipEpochStale(stale409))
        XCTAssertFalse(E2eRepository.isDefiniteTerminalMembershipRejection(stale409, action: "remove"))

        let staleStructuredReason = ErmisApiError(
            type: .unknown,
            statusCode: 400,
            message: "stale transition epoch",
            reason: "epoch_stale"
        )
        XCTAssertTrue(E2eRepository.isMembershipEpochStale(staleStructuredReason))
        XCTAssertFalse(E2eRepository.isDefiniteTerminalMembershipRejection(staleStructuredReason, action: "remove"))

        // Generation / GroupId identity mismatch MUST NOT be misclassified as epoch_stale!
        let identityMismatch = ErmisApiError(
            type: .inputNotCorrect,
            statusCode: 400,
            message: "MLS generation, GroupId, or epoch does not match the expected transition state"
        )
        XCTAssertFalse(
            E2eRepository.isMembershipEpochStale(identityMismatch),
            "Identity mismatch must NOT be misclassified as epoch_stale"
        )
        XCTAssertTrue(
            E2eRepository.isDefiniteTerminalMembershipRejection(identityMismatch, action: "remove"),
            "Identity mismatch must classify as terminal mismatch rejection"
        )

        // Transition pending & revoked device 403 must NOT abort staged artifact or misclassify as epoch_stale
        let transitionPending503 = ErmisApiError(
            type: .unknown,
            statusCode: 503,
            message: "mls_transition_pending: retry later"
        )
        XCTAssertFalse(E2eRepository.isMembershipEpochStale(transitionPending503))
        XCTAssertFalse(E2eRepository.isDefiniteTerminalMembershipRejection(transitionPending503, action: "remove"))

        let deviceRevoked403 = ErmisApiError(
            type: .noPermission,
            statusCode: 403,
            message: "Device registration revoked",
            reason: "mls_device_unauthorized"
        )
        XCTAssertFalse(E2eRepository.isMembershipEpochStale(deviceRevoked403))
        XCTAssertFalse(E2eRepository.isDefiniteTerminalMembershipRejection(deviceRevoked403, action: "remove"))
    }

    // MARK: - 5. #8 Canonical Realtime mls:{cid} ProtocolType::Commit Delivery (No Raw {cid} Echo)

    func testRealtimeCommitEvictionProcessesCanonicalMlsOutboxEventAndIgnoresRawCidEcho() throws {
        let proj = "22222222-2222-2222-2222-222222222222"
        let cid = try ChannelId(cid: "team:\(proj):eviction-rt")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        // Build real 3-member OpenMLS group at epoch 1: alice (local), bob (evictor), ghost (self-left)
        let aliceProvider = try XCTUnwrap(h.client.provider)
        let aliceIdentity = try XCTUnwrap(h.client.identity)
        let bobProvider = Provider()
        let bobIdentity = try Identity(provider: bobProvider, userId: "bob")
        let bobKp = try bobIdentity.keyPackage(provider: bobProvider)
        let ghostProvider = Provider()
        let ghostIdentity = try Identity(provider: ghostProvider, userId: "ghost")
        let ghostKp = try ghostIdentity.keyPackage(provider: ghostProvider)

        let aliceGroup = try Group.createWithCid(provider: aliceProvider, founder: aliceIdentity, cid: cid.rawValue)
        let initBundle = try aliceGroup.addMembers(provider: aliceProvider, sender: aliceIdentity, newMembers: [bobKp, ghostKp])
        try aliceGroup.mergePendingCommit(provider: aliceProvider)
        try aliceGroup.saveState(provider: aliceProvider)
        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: try XCTUnwrap(initBundle.welcome),
            ratchetTree: aliceGroup.exportRatchetTree()
        )
        XCTAssertEqual(try h.client.loadGroup(with: cid.rawValue).epoch(), 1)

        // Bob produces eviction commit removing "ghost" (advances epoch 1 -> 2)
        let ghostIndices = bobGroup.membersByUserId(userId: "ghost").map(\.index)
        XCTAssertEqual(ghostIndices.count, 1)
        let evictionBundle = try bobGroup.removeMembers(
            provider: bobProvider,
            sender: bobIdentity,
            memberIndices: ghostIndices
        )
        try bobGroup.mergePendingCommit(provider: bobProvider)
        let commitBase64 = evictionBundle.commit.base64EncodedString()

        // 1) Raw ephemeral `{cid}` echo (NO canonical `event_id` or `acceptance_context`) MUST decode with nil envelope and be ignored!
        let rawEchoJSON = #"""
        {
          "type": "protocol",
          "cid": "\#(cid.rawValue)",
          "created_at": "2026-12-30T00:01:00.000Z",
          "protocol_data": {
            "type": "commit",
            "epoch": 2,
            "group_generation": 0,
            "user": {"id": "bob", "name": "Bob"},
            "device_id": "bob-dev-1",
            "commit": "\#(commitBase64)",
            "target_user_ids": ["ghost"],
            "created_at": "2026-12-30T00:01:00.000Z"
          }
        }
        """#
        let rawPayload = try JSONDecoder.default.decode(EventPayload.self, from: Data(rawEchoJSON.utf8))
        XCTAssertNotNil(rawPayload.mlsProtocol)
        XCTAssertNil(rawPayload.mlsSyncEnvelope, "Raw ephemeral {cid} echo without canonical event_id must NOT build a canonical envelope")
        let rawEventDTO = try XCTUnwrap(try rawPayload.event() as? MLSEventDTO)
        var rawDomainEvent: Event?
        try h.db.writeAndWait { session in
            rawDomainEvent = rawEventDTO.toDomainEvent(session: session)
        }
        h.eventCenter.process([try XCTUnwrap(rawDomainEvent)])
        // Wait briefly for queue flush and prove raw echo did NOT mutate group epoch
        let waitRaw = expectation(description: "raw echo ignored")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { waitRaw.fulfill() }
        wait(for: [waitRaw], timeout: 2)
        XCTAssertEqual(try h.client.loadGroup(with: cid.rawValue).epoch(), 1, "Raw {cid} echo must be ignored")

        // 2) Canonical `mls:{cid}` durable outbox event WITH `event_id` & `acceptance_context` advances epoch cleanly!
        let canonicalEventId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let canonicalOutboxJSON = #"""
        {
          "type": "protocol",
          "event_id": "\#(canonicalEventId)",
          "cid": "\#(cid.rawValue)",
          "created_at": "2026-12-30T00:01:00.000Z",
          "acceptance_context": {
            "version": 1,
            "provenance": "bellboy_transition_v1",
            "event_id": "\#(canonicalEventId)",
            "cid": "\#(cid.rawValue)",
            "group_generation": 0,
            "epoch": 2
          },
          "protocol_data": {
            "type": "commit",
            "epoch": 2,
            "group_generation": 0,
            "user": {"id": "bob", "name": "Bob"},
            "device_id": "bob-dev-1",
            "commit": "\#(commitBase64)",
            "target_user_ids": ["ghost"],
            "created_at": "2026-12-30T00:01:00.000Z"
          }
        }
        """#
        let canonicalPayload = try JSONDecoder.default.decode(EventPayload.self, from: Data(canonicalOutboxJSON.utf8))
        let canonicalEnvelope = try XCTUnwrap(canonicalPayload.mlsSyncEnvelope)
        XCTAssertEqual(canonicalEnvelope.eventId, canonicalEventId)
        let rawEnvelopeObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: canonicalEnvelope.rawEnvelope) as? [String: Any]
        )
        let dataObj = try XCTUnwrap(rawEnvelopeObj["data"] as? [String: Any])
        let acceptanceObj = try XCTUnwrap(dataObj["acceptance_context"] as? [String: Any])
        XCTAssertEqual(acceptanceObj["event_id"] as? String, canonicalEventId)
        XCTAssertEqual(acceptanceObj["cid"] as? String, cid.rawValue)
        XCTAssertEqual(acceptanceObj["epoch"] as? Int, 2)

        let canonicalEventDTO = try XCTUnwrap(try canonicalPayload.event() as? MLSEventDTO)
        var canonicalDomainEvent: Event?
        try h.db.writeAndWait { session in
            canonicalDomainEvent = canonicalEventDTO.toDomainEvent(session: session)
        }
        h.eventCenter.process([try XCTUnwrap(canonicalDomainEvent)])

        let epochAdvanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? h.client.loadGroup(with: cid.rawValue).epoch()) == 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [epochAdvanced], timeout: 5), .completed)
        let updatedGroup = try h.client.loadGroup(with: cid.rawValue)
        XCTAssertEqual(updatedGroup.epoch(), 2)
        XCTAssertTrue(updatedGroup.membersByUserId(userId: "ghost").isEmpty, "Eviction commit must remove ghost leaf")
    }

    // MARK: - 6. #11-P0 Gated Topic Bootstrap: X-Device-ID, epoch: 0, Eligibility Filtering & welcome_target_user_ids

    func testGatedTopicEndpointSendsXDeviceIdHeaderWhilePlainTopicDoesNot() throws {
        let proj = "33333333-3333-3333-3333-333333333333"
        let parentCid = try ChannelId(cid: "team:\(proj):parent-hdr")
        let topicCid = try ChannelId(cid: "topic:\(proj):gated-hdr")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        let encoder = try XCTUnwrap(h.api.encoder as? DefaultRequestEncoder)
        let token = try Token(rawValue: makeTestJwt(userId: "alice", projectId: proj))
        let provider = StubConnectionProvider(token: token)
        encoder.connectionProviderDelegate = provider
        let expectedDeviceId = try XCTUnwrap(h.deviceStore.canonicalDeviceId(for: "alice"))

        var gatedDetail = ChannelEditDetailPayload(
            cid: topicCid, name: "Gated", description: nil, imageURL: nil, isPublic: false,
            saveMessage: true, members: ["alice", "bob"], invites: [], coolDownDuration: nil, filterWords: nil, gate: true
        )
        gatedDetail.mlsEnabled = true
        gatedDetail.epoch = 0
        gatedDetail.groupInfo = [1, 2, 3]
        gatedDetail.ratchetTree = [4, 5, 6]
        let gatedQuery = ChannelQuery(channelPayload: gatedDetail, projectId: proj, parentCid: parentCid, mlsEnabled: true)
        let gatedEndpoint: Endpoint<ChannelPayload> = .createTopic(isUpdate: false, query: gatedQuery)
        XCTAssertTrue(gatedEndpoint.needDeviceId, "Gated E2EE topic creation MUST require X-Device-ID")

        let expGatedReq = expectation(description: "encode gated topic request")
        encoder.encodeRequest(for: gatedEndpoint) { result in
            switch result {
            case .success(let req):
                XCTAssertEqual(req.value(forHTTPHeaderField: "X-Device-ID"), expectedDeviceId)
            case .failure(let err):
                XCTFail("Encoding gated topic failed: \(err)")
            }
            expGatedReq.fulfill()
        }
        wait(for: [expGatedReq], timeout: 5)

        // Plain non-MLS topic should not require device ID
        let plainDetail = ChannelEditDetailPayload(
            cid: topicCid, name: "Plain", description: nil, imageURL: nil, isPublic: true,
            saveMessage: true, members: [], invites: [], coolDownDuration: nil, filterWords: nil, gate: false
        )
        let plainQuery = ChannelQuery(channelPayload: plainDetail, projectId: proj, parentCid: parentCid, mlsEnabled: false)
        let plainEndpoint: Endpoint<ChannelPayload> = .createTopic(isUpdate: false, query: plainQuery)
        XCTAssertFalse(plainEndpoint.needDeviceId)
    }

    func testGatedTopicEligibilityFilteringExcludesIneligibleMembersAndRetainsMutedActiveMembers() throws {
        // Pure helper unit matrix
        let parentRoster: [KeyPackageIdempotency.MemberBootstrapEligibilityInput] = [
            .init(userId: "alice", role: .owner),
            .init(userId: "bob", role: .member),
            .init(userId: "carol-muted", role: .member, isBanned: false, isBlocked: false),
            .init(userId: "mod", role: .moderator),
            .init(userId: "dave-pending", role: .pending),
            .init(userId: "erin-rejected", role: .rejected),
            .init(userId: "frank-skipped", role: .skipped),
            .init(userId: "grace-banned", role: .member, isBanned: true),
            .init(userId: "heidi-blocked", role: .member, isBlocked: true),
        ]

        let filtered = KeyPackageIdempotency.filterGatedTopicBootstrapTargets(
            requestedUserIds: [
                "alice", "bob", "carol-muted", "mod",
                "dave-pending", "erin-rejected", "frank-skipped",
                "grace-banned", "heidi-blocked", "outsider"
            ],
            currentUserId: "alice",
            parentMembers: parentRoster,
            parentRosterComplete: true
        )
        XCTAssertEqual(filtered.eligibleTargets, ["alice", "bob", "carol-muted", "mod"])
        XCTAssertEqual(
            filtered.excludedUserIds,
            ["dave-pending", "erin-rejected", "frank-skipped", "grace-banned", "heidi-blocked"]
        )

        // Empty requestedUserIds derives from eligible parent members only
        let derived = KeyPackageIdempotency.filterGatedTopicBootstrapTargets(
            requestedUserIds: [],
            currentUserId: "alice",
            parentMembers: parentRoster,
            parentRosterComplete: true
        )
        XCTAssertEqual(derived.eligibleTargets, ["alice", "bob", "carol-muted", "mod"])

        // End-to-end gated topic bootstrap via ChannelUpdater.update with seeded Core Data parent Team
        let proj = "44444444-4444-4444-4444-444444444444"
        let parentCid = try ChannelId(cid: "team:\(proj):parent-elig")
        let topicCid = try ChannelId(cid: "topic:\(proj):gated-elig")
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        // Seed parent Team with Owner, Active, Group-Admin-Muted Active, Pending, Rejected, Skipped, Banned, Blocked
        try h.db.writableContext.performAndWait {
            let ctx = h.db.writableContext
            let parent = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: ctx) as! ChannelDTO
            let now = Date().bridgeDate
            parent.cid = parentCid.rawValue
            parent.typeRawValue = parentCid.type.rawValue
            parent.createdAt = now
            parent.updatedAt = now
            parent.mlsEnabled = true
            parent.mlsEpoch = 1
            parent.memberCount = 5 // alice, bob, carol-muted, grace-banned, heidi-blocked (joined roles in Bellboy count)

            func addMember(
                _ uid: String,
                role: MemberRole,
                banned: Bool = false,
                blocked: Bool = false,
                restrictedUntil: Date? = nil
            ) {
                let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: ctx) as! UserDTO
                user.projectId = proj
                user.id = uid + proj
                user.setValue(false, forKey: "isOnline")
                user.setValue([String](), forKey: "teams")
                let member = NSEntityDescription.insertNewObject(forEntityName: "MemberDTO", into: ctx) as! MemberDTO
                member.setValue(parent.cid + uid, forKey: "id")
                member.user = user
                member.channelRoleRaw = role.rawValue
                member.isBanned = banned
                member.isBlocked = blocked
                if let restrictedUntil {
                    member.isRestricted = true
                    member.restrictedUntil = restrictedUntil.bridgeDate
                }
                member.channel = parent
                parent.members.insert(member)
                if uid == "alice" {
                    parent.membership = member
                }
            }

            addMember("alice", role: .owner)
            addMember("bob", role: .member)
            addMember("carol-muted", role: .member, restrictedUntil: Date().addingTimeInterval(3600))
            addMember("dave-pending", role: .pending)
            addMember("erin-rejected", role: .rejected)
            addMember("frank-skipped", role: .skipped)
            addMember("grace-banned", role: .member, banned: true)
            addMember("heidi-blocked", role: .member, blocked: true)
            try ctx.save()
        }
        h.db.viewContext.performAndWait { h.db.viewContext.refreshAllObjects() }

        let bobProvider = Provider()
        let bobId = try Identity(provider: bobProvider, userId: "bob")
        let bobKpBytes = try XCTUnwrap(try bobId.keyPackages(provider: bobProvider, count: 1).first).toBytes()

        let carolProvider = Provider()
        let carolId = try Identity(provider: carolProvider, userId: "carol-muted")
        let carolKpBytes = try XCTUnwrap(try carolId.keyPackages(provider: carolProvider, count: 1).first).toBytes()

        let daveProvider = Provider()
        let daveId = try Identity(provider: daveProvider, userId: "dave-pending")
        let daveKpBytes = try XCTUnwrap(try daveId.keyPackages(provider: daveProvider, count: 1).first).toBytes()

        // Even if server response tries to include a pending user KP, client defense-in-depth must drop it!
        h.api.consumeBatchHandler = { _, cb in
            let jsonObj: [String: Any] = [
                "members": [
                    ["user_id": "bob", "key_packages": [["key_package": bobKpBytes.base64EncodedString(), "device_id": "bob-dev"]]],
                    ["user_id": "carol-muted", "key_packages": [["key_package": carolKpBytes.base64EncodedString(), "device_id": "carol-dev"]]],
                    ["user_id": "dave-pending", "key_packages": [["key_package": daveKpBytes.base64EncodedString(), "device_id": "dave-dev"]]],
                ],
                "outcomes": [
                    ["user_id": "bob", "outcome": "ok"],
                    ["user_id": "carol-muted", "outcome": "ok"],
                ]
            ]
            let data = try! JSONSerialization.data(withJSONObject: jsonObj)
            cb(.success(try! JSONDecoder().decode(ConsumeKeyPackagesPayload.self, from: data)))
        }

        let detail = ChannelEditDetailPayload(
            cid: topicCid,
            name: "GatedElig",
            description: nil,
            imageURL: nil,
            isPublic: false,
            saveMessage: true,
            members: [
                "alice", "bob", "carol-muted",
                "dave-pending", "erin-rejected", "frank-skipped",
                "grace-banned", "heidi-blocked"
            ],
            invites: [],
            coolDownDuration: nil,
            filterWords: nil,
            gate: true
        )
        let query = ChannelQuery(channelPayload: detail, projectId: proj, parentCid: parentCid, mlsEnabled: true)
        let expCreate = expectation(description: "gated topic created with filtered roster")
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { res in
            if case .failure(let err) = res {
                XCTFail("Expected gated topic creation to succeed, got \(err)")
            }
            expCreate.fulfill()
        }
        wait(for: [expCreate], timeout: 5)

        // 1) KP fetch requested ONLY eligible members (including Group Admin Muted active carol-muted!)
        XCTAssertEqual(h.api.consumeBatchBodies.count, 1)
        XCTAssertEqual(h.api.consumeBatchBodies[0].userIds, ["alice", "bob", "carol-muted"])
        XCTAssertEqual(h.api.consumeBatchBodies[0].purpose, .createGatedTopic)

        // 2) createTopic sent X-Device-ID flag, initial epoch == 0, gate == true, and eligible-only welcome_target_user_ids!
        XCTAssertEqual(h.api.createTopicRequests.count, 1)
        let sent = h.api.createTopicRequests[0]
        XCTAssertTrue(sent.needDeviceId, "Gated topic createTopic MUST send X-Device-ID")
        let dataObj = try XCTUnwrap(sent.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(dataObj["epoch"] as? Int, 0, "Initial gated topic bootstrap epoch MUST be 0")
        XCTAssertEqual(dataObj["gate"] as? Bool, true)
        XCTAssertEqual(dataObj["mls_enabled"] as? Bool, true)
        XCTAssertEqual(
            dataObj["welcome_target_user_ids"] as? [String],
            ["bob", "carol-muted"],
            "welcome_target_user_ids must include only eligible KP-covered members and exclude Pending/Rejected/Skipped/Banned/Blocked"
        )

        // 3) Local MLS group activated at epoch 1 and tree contains ZERO ineligible members!
        let topicGroup = try h.client.loadGroup(with: topicCid.rawValue)
        XCTAssertEqual(topicGroup.epoch(), 1)
        let leafUserIds = Set(topicGroup.members().map(\.userId))
        XCTAssertEqual(leafUserIds, ["alice", "bob", "carol-muted"])
    }
}
