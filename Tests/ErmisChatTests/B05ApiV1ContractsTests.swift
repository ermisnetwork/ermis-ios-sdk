//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import XCTest
import open_mls_ios
@testable import ErmisChat

/// Comprehensive verification suite for Branch B05 (`feat/api_v1_and_contracts`):
/// - `#6`: Omit redundant bootstrap `commit` on create channel, enable encryption, and gated topic bootstrap while keeping creator local OpenMLS merge intact and keeping `commit` required on live mutations.
/// - `#9`: Base64 wire contract audit across all outbound MLS binary encoders + HTTP header & WS query negotiation.
/// - `#10`: Shared DM `channel_id` golden test vectors bit-for-bit across both member orders & canonical `POST /channels/messaging/query` path.
/// - `#16` + `#20`: `GET /v1/capabilities` `kp_health_v2` decoding, additive `KeyPackagesCountPayload` v2 fields, proactive refill on `recommended_action == "refill"`, and bounded `next_check_after_seconds` continuation scheduling.
final class B05ApiV1ContractsTests: XCTestCase {

    // MARK: - Helpers

    private final class B05SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class B05FixtureProtocol: URLProtocol {
        static var handler: ((URLRequest) throws -> (Int, Data))?
        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "b05-kp.invalid"
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            do {
                let (status, bytes) = try Self.handler?(request) ?? (500, Data())
                let response = try XCTUnwrap(
                    HTTPURLResponse(
                        url: XCTUnwrap(request.url),
                        statusCode: status,
                        httpVersion: nil,
                        headerFields: nil
                    )
                )
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: bytes)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        override func stopLoading() {}
    }

    private final class B05FixtureEncoder: DefaultRequestEncoder {
        override func encodeRequest<ResponsePayload: Decodable>(
            for endpoint: Endpoint<ResponsePayload>,
            completion: @escaping (Result<URLRequest, Error>) -> Void
        ) {
            do {
                var request = URLRequest(url: baseURL.appendingPathComponent(endpoint.path.value))
                request.httpMethod = endpoint.method.rawValue
                request.setValue(
                    E2eeByteWireFormat.headerValue,
                    forHTTPHeaderField: E2eeByteWireFormat.headerName
                )
                for (key, value) in endpoint.headers {
                    request.setValue(value, forHTTPHeaderField: key)
                }
                if let body = endpoint.body {
                    request.httpBody = try JSONEncoder.ermis.encode(AnyEncodable(body))
                }
                completion(.success(request))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private final class B05MockAPIClient: APIClient {
        let lock = NSLock()
        var createChannelRequests: [(path: String, query: ChannelQuery, bodyJSON: [String: Any])] = []
        var createTopicRequests: [(path: String, query: ChannelQuery, bodyJSON: [String: Any])] = []
        var enableRequests: [(cid: ChannelId, body: EnableEncryptionRequestBody, bodyJSON: [String: Any])] = []
        var lastSubmittedGroupInfo: Data?

        var capabilitiesHandler: ((@escaping (Result<ServerCapabilitiesPayload, Error>) -> Void) -> Void)?
        var consumeBatchHandler: ((ConsumeKeyPackagesBatchRequestBody, @escaping (Result<ConsumeKeyPackagesPayload, Error>) -> Void) -> Void)?
        var consumeChannelHandler: ((ChannelId, @escaping (Result<ConsumeKeyPackagesPayload, Error>) -> Void) -> Void)?
        var getGroupInfoHandler: ((ChannelId, @escaping (Result<GroupInfoPayload, Error>) -> Void) -> Void)?

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            switch endpoint.path {
            case .capabilities:
                lock.lock()
                let handler = capabilitiesHandler
                lock.unlock()
                if let handler {
                    handler { res in completion(res.map { $0 as! Response }) }
                } else {
                    completion(.success(
                        ServerCapabilitiesPayload(
                            apiVersion: 1,
                            features: .init(
                                selfRemoveImplicit: true,
                                e2eeInviteJoinMode: true,
                                kpHealthV2: true
                            )
                        ) as! Response
                    ))
                }
            case .consumeKeyPackagesBatch:
                guard let body = endpoint.body as? ConsumeKeyPackagesBatchRequestBody else {
                    completion(.failure(ClientError.Unexpected("bad batch body")))
                    return
                }
                lock.lock()
                let handler = consumeBatchHandler
                lock.unlock()
                if let handler {
                    handler(body) { res in completion(res.map { $0 as! Response }) }
                } else {
                    let empty = try! JSONDecoder().decode(Response.self, from: Data(#"{"members":[],"outcomes":[]}"#.utf8))
                    completion(.success(empty))
                }
            case .consumeKeyPackages(let cid):
                lock.lock()
                let handler = consumeChannelHandler
                lock.unlock()
                if let handler {
                    handler(cid) { res in completion(res.map { $0 as! Response }) }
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
                createChannelRequests.append((path: endpoint.path.value, query: q, bodyJSON: json))
                if let gi = q.channelPayload?.groupInfo { lastSubmittedGroupInfo = Data(gi) }
                lock.unlock()
                let resolvedCid = q.channelPayload?.cid ?? q.cid ?? (try! ChannelId(cid: "team:\(q.projectId):created"))
                completion(.success(Self.makeChannelPayload(
                    cid: resolvedCid,
                    mlsEnabled: q.mlsEnabled == true,
                    inviteJoinMode: q.channelPayload?.e2eeInviteJoinMode
                ) as! Response))
            case .createTopic:
                guard let q = endpoint.body as? ChannelQuery else {
                    completion(.failure(ClientError.Unexpected("bad createTopic body")))
                    return
                }
                let encodedData = (try? JSONEncoder.ermis.encode(q)) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                createTopicRequests.append((path: endpoint.path.value, query: q, bodyJSON: json))
                if let gi = q.channelPayload?.groupInfo { lastSubmittedGroupInfo = Data(gi) }
                lock.unlock()
                let resolvedCid = q.channelPayload?.cid ?? q.cid!
                completion(.success(Self.makeChannelPayload(
                    cid: resolvedCid,
                    parentCid: q.parentCid,
                    mlsEnabled: q.mlsEnabled == true,
                    gate: q.channelPayload?.gate,
                    inviteJoinMode: q.channelPayload?.e2eeInviteJoinMode
                ) as! Response))
            case .enableEncryption(let cid):
                guard let body = endpoint.body as? EnableEncryptionRequestBody else {
                    completion(.failure(ClientError.Unexpected("bad enableEncryption body")))
                    return
                }
                let encodedData = (try? JSONEncoder.ermis.encode(body)) ?? Data()
                let json = (try? JSONSerialization.jsonObject(with: encodedData) as? [String: Any]) ?? [:]
                lock.lock()
                enableRequests.append((cid: cid, body: body, bodyJSON: json))
                lastSubmittedGroupInfo = Data(body.groupInfo)
                lock.unlock()
                completion(.success(EmptyResponse() as! Response))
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
            case .e2eChannelSync:
                let empty = try! JSONDecoder.default.decode(
                    E2eChannelSyncPayload.self,
                    from: Data(#"{"events":[],"has_more":false}"#.utf8)
                )
                completion(.success(empty as! Response))
            case .e2eSync:
                let empty = try! JSONDecoder.default.decode(
                    E2eSyncPayload.self,
                    from: Data(#"{"channels":{}}"#.utf8)
                )
                completion(.success(empty as! Response))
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
            inviteJoinMode: E2eeInviteJoinMode? = nil
        ) -> ChannelPayload {
            var channelObj: [String: Any] = [
                "cid": cid.rawValue,
                "id": cid.id,
                "type": cid.type.rawValue,
                "created_at": "2026-12-31T00:00:00.000Z",
                "updated_at": "2026-12-31T00:00:00.000Z",
                "member_count": 2,
                "mls_enabled": mlsEnabled,
                "mls_epoch": mlsEnabled ? mlsEpoch : 0,
                "members": [
                    [
                        "user_id": "alice",
                        "channel_role": "owner",
                        "user": ["id": "alice", "name": "alice"],
                        "created_at": "2026-12-31T00:00:00.000Z",
                        "updated_at": "2026-12-31T00:00:00.000Z",
                    ],
                    [
                        "user_id": "bob",
                        "channel_role": "member",
                        "user": ["id": "bob", "name": "bob"],
                        "created_at": "2026-12-31T00:00:00.000Z",
                        "updated_at": "2026-12-31T00:00:00.000Z",
                    ],
                ],
            ]
            if let parentCid { channelObj["parent_cid"] = parentCid.rawValue }
            if let gate { channelObj["gate"] = gate }
            if mlsEnabled, let inviteJoinMode {
                channelObj["e2ee_invite_join_mode"] = inviteJoinMode.rawValue
            }
            let root: [String: Any] = ["channel": channelObj, "messages": [], "read": []]
            let data = try! JSONSerialization.data(withJSONObject: root)
            return try! JSONDecoder.default.decode(ChannelPayload.self, from: data)
        }

        static func makeGroupInfoPayload(cid: ChannelId, groupInfo: Data, epoch: Int) -> GroupInfoPayload {
            let obj: [String: Any] = [
                "channel": [
                    "id": cid.id,
                    "type": cid.type.rawValue,
                    "cid": cid.rawValue,
                    "mls_enabled": true,
                    "mls_epoch": epoch,
                    "created_at": "2026-12-31T00:00:00Z",
                    "updated_at": "2026-12-31T00:00:00Z",
                ],
                "group_info": groupInfo.base64EncodedString(),
                "epoch": epoch,
                "hash": "sha256-b05-fixture",
                "is_stale": false,
                "group_generation": 0,
                "group_id": NSNull(),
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
        let client: MlsClient
        let db: DatabaseContainer
        let api: B05MockAPIClient
        let repo: E2eRepository
        let updater: ChannelUpdater

        func tearDown() {
            repo.reset()
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private func makeHarness(userId: String = "alice") throws -> Harness {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("b05-ios-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "b05.ios.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: B05SecureStore())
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
        let api = B05MockAPIClient(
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
            client: client,
            db: db,
            api: api,
            repo: repo,
            updater: updater
        )
    }

    private func makePipelineFixture(_ body: (MlsClient, MlsKeyPackageWorkStore, APIClient) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b05-kp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "b05-kp-work-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: B05SecureStore())
        let client = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults)
        try client.setup(with: "b05-kp-user")
        let store = try client.keyPackageWorkStore(origin: "https://b05-kp.invalid")

        let base = try XCTUnwrap(URL(string: "https://b05-kp.invalid"))
        let encoder = B05FixtureEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [B05FixtureProtocol.self]
        let api = APIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        defer {
            api.session.invalidateAndCancel()
            B05FixtureProtocol.handler = nil
        }
        try body(client, store, api)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func readRequestBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody, !body.isEmpty {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    private func assertCanonicalBase64String(_ value: Any?, expectedBytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) throws {
        let str = try XCTUnwrap(value as? String, "Expected canonical Base64 string, not JSON byte array or nil", file: file, line: line)
        XCTAssertFalse(value is [NSNumber], "Must never serialize MLS bytes as JSON number array", file: file, line: line)
        XCTAssertEqual(str, E2eeBytesCodec.encode(expectedBytes), file: file, line: line)
        XCTAssertEqual(try E2eeBytesCodec.decodeCanonicalBase64(str), expectedBytes, file: file, line: line)
    }

    // MARK: - #20 Capabilities `kp_health_v2`

    func testServerCapabilitiesDecodesKpHealthV2AndLegacyFallback() throws {
        let fullFrozenJSON = #"""
        {
          "api_version": 1,
          "supported_api_versions": [1],
          "auth_mode": "sdk",
          "features": {
            "e2ee_base64_wire": true,
            "e2ee_byte_legacy_enabled": false,
            "logical_mls_device_registration": true,
            "key_package_ownership": true,
            "group_info_repair": true,
            "mls_rebootstrap": false,
            "batch_external_join": false,
            "inline_external_join_receipt": false,
            "kp_health_v2": true,
            "self_remove_implicit": true,
            "e2ee_invite_join_mode": true,
            "jwt_device_id_mode": "header_only"
          }
        }
        """#
        let decoded = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(fullFrozenJSON.utf8))
        XCTAssertEqual(decoded.apiVersion, 1)
        XCTAssertTrue(decoded.features.kpHealthV2)
        XCTAssertTrue(decoded.features.selfRemoveImplicit)
        XCTAssertTrue(decoded.features.e2eeInviteJoinMode)

        // Legacy Bellboy omitting `kp_health_v2` defaults cleanly to `false`.
        let legacyJSON = #"{"api_version":1,"features":{"self_remove_implicit":true}}"#
        let legacy = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(legacy.features.kpHealthV2)
        XCTAssertTrue(legacy.features.selfRemoveImplicit)
        XCTAssertFalse(legacy.features.e2eeInviteJoinMode)

        // Fallback on 404 / network error defaults `kpHealthV2 == false`.
        XCTAssertFalse(ServerCapabilitiesPayload.fallback.features.kpHealthV2)
    }

    // MARK: - #16 KP Owner Health Inventory v2

    func testKeyPackagesCountPayloadDecodesAdditiveV2FieldsAndLegacyFallback() throws {
        let v2JSON = #"""
        {
          "remaining": 80,
          "usable_count": 80,
          "expiring_count": 12,
          "expiry_unknown_count": 3,
          "earliest_expiry_at": "2027-01-15T00:00:00Z",
          "target": 100,
          "low_watermark": 50,
          "requested_delta": 20,
          "refill_generation": 4,
          "signer_recovery_required": false,
          "pool_status": "healthy",
          "recommended_action": "refill",
          "next_check_after_seconds": 3600
        }
        """#
        let v2 = try JSONDecoder.default.decode(KeyPackagesCountPayload.self, from: Data(v2JSON.utf8))
        XCTAssertEqual(v2.remaining, 80)
        XCTAssertEqual(v2.usableCount, 80)
        XCTAssertEqual(v2.effectiveUsableCount, 80)
        XCTAssertEqual(v2.expiringCount, 12)
        XCTAssertEqual(v2.expiryUnknownCount, 3)
        XCTAssertEqual(v2.earliestExpiryAt, "2027-01-15T00:00:00Z")
        XCTAssertEqual(v2.target, 100)
        XCTAssertEqual(v2.lowWatermark, 50)
        XCTAssertEqual(v2.requestedDelta, 20)
        XCTAssertEqual(v2.refillGeneration, 4)
        XCTAssertEqual(v2.signerRecoveryRequired, false)
        XCTAssertEqual(v2.poolStatus, "healthy")
        XCTAssertEqual(v2.recommendedAction, "refill")
        XCTAssertEqual(v2.nextCheckAfterSeconds, 3600)

        // Empty usable pool with null earliest_expiry_at.
        let emptyV2JSON = #"""
        {
          "remaining": 0,
          "usable_count": 0,
          "expiring_count": 0,
          "expiry_unknown_count": 0,
          "earliest_expiry_at": null,
          "target": 100,
          "low_watermark": 50,
          "requested_delta": 100,
          "refill_generation": 7,
          "signer_recovery_required": false,
          "pool_status": "critical",
          "recommended_action": "refill",
          "next_check_after_seconds": 60
        }
        """#
        let emptyV2 = try JSONDecoder.default.decode(KeyPackagesCountPayload.self, from: Data(emptyV2JSON.utf8))
        XCTAssertEqual(emptyV2.usableCount, 0)
        XCTAssertNil(emptyV2.earliestExpiryAt)
        XCTAssertEqual(emptyV2.poolStatus, "critical")
        XCTAssertEqual(emptyV2.recommendedAction, "refill")
        XCTAssertEqual(emptyV2.nextCheckAfterSeconds, 60)

        // Legacy server omitting all v2 additive fields.
        let legacyJSON = #"{"remaining":75,"target":100,"low_watermark":50,"requested_delta":25,"refill_generation":null}"#
        let legacy = try JSONDecoder.default.decode(KeyPackagesCountPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.remaining, 75)
        XCTAssertNil(legacy.usableCount)
        XCTAssertEqual(legacy.effectiveUsableCount, 75)
        XCTAssertNil(legacy.expiringCount)
        XCTAssertNil(legacy.expiryUnknownCount)
        XCTAssertNil(legacy.earliestExpiryAt)
        XCTAssertNil(legacy.poolStatus)
        XCTAssertNil(legacy.recommendedAction)
        XCTAssertNil(legacy.nextCheckAfterSeconds)
        XCTAssertNil(legacy.signerRecoveryRequired)

        // Unknown future enum values decode without failure.
        let futureJSON = #"""
        {
          "remaining": 90,
          "usable_count": 90,
          "target": 100,
          "low_watermark": 50,
          "requested_delta": 10,
          "refill_generation": null,
          "pool_status": "future_status",
          "recommended_action": "future_action",
          "next_check_after_seconds": 900
        }
        """#
        let future = try JSONDecoder.default.decode(KeyPackagesCountPayload.self, from: Data(futureJSON.utf8))
        XCTAssertEqual(future.poolStatus, "future_status")
        XCTAssertEqual(future.recommendedAction, "future_action")
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.batchSize(for: future), 0)
    }

    func testKeyPackageRefillPolicyHonorsProactiveV2RecommendedActionAndRejectsContradictions() {
        // Proactive refill on recommended_action == "refill" even when refill_generation is nil
        // (e.g. expiring KPs push usable_count - expiring_count < low_watermark or proactive top-up).
        let proactive = KeyPackagesCountPayload(
            remaining: 80,
            usableCount: 80,
            expiringCount: 12,
            expiryUnknownCount: 0,
            earliestExpiryAt: "2027-01-15T00:00:00Z",
            target: 100,
            lowWatermark: 50,
            signerRecoveryRequired: false,
            requestedDelta: 20,
            refillGeneration: nil,
            poolStatus: "healthy",
            recommendedAction: "refill",
            nextCheckAfterSeconds: 3600
        )
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.batchSize(for: proactive), 20)

        // Pool already at cap (requested_delta == 0) with expiring KPs -> valid 0 (no upload, wait next_check).
        let atCapExpiring = KeyPackagesCountPayload(
            remaining: 100,
            usableCount: 100,
            expiringCount: 60,
            expiryUnknownCount: 0,
            target: 100,
            lowWatermark: 50,
            signerRecoveryRequired: false,
            requestedDelta: 0,
            refillGeneration: nil,
            poolStatus: "low",
            recommendedAction: "refill",
            nextCheckAfterSeconds: 300
        )
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.batchSize(for: atCapExpiring), 0)

        // Healthy with recommended_action == "none" and no refill_generation -> 0.
        let idle = KeyPackagesCountPayload(
            remaining: 80,
            usableCount: 80,
            expiringCount: 0,
            expiryUnknownCount: 0,
            target: 100,
            lowWatermark: 50,
            signerRecoveryRequired: false,
            requestedDelta: 20,
            refillGeneration: nil,
            poolStatus: "healthy",
            recommendedAction: "none",
            nextCheckAfterSeconds: 1800
        )
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.batchSize(for: idle), 0)

        // Recovery required without durable refill_generation remains valid (pipeline caps upload to 1).
        let recovery = KeyPackagesCountPayload(
            remaining: 0,
            usableCount: 0,
            target: 100,
            lowWatermark: 50,
            signerRecoveryRequired: true,
            requestedDelta: 100,
            refillGeneration: nil,
            poolStatus: "recovery_required",
            recommendedAction: "rotate_and_refill",
            nextCheckAfterSeconds: 60
        )
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.batchSize(for: recovery), 100)

        // Mismatched usable_count != remaining fails closed.
        let mismatched = KeyPackagesCountPayload(
            remaining: 80,
            usableCount: 79,
            target: 100,
            lowWatermark: 50,
            requestedDelta: 20,
            refillGeneration: nil,
            recommendedAction: "refill"
        )
        XCTAssertNil(E2eeKeyPackageRefillPolicy.batchSize(for: mismatched))

        // Negative expiring_count fails closed.
        let negExpiring = KeyPackagesCountPayload(
            remaining: 80,
            usableCount: 80,
            expiringCount: -1,
            target: 100,
            lowWatermark: 50,
            requestedDelta: 20,
            refillGeneration: nil,
            recommendedAction: "refill"
        )
        XCTAssertNil(E2eeKeyPackageRefillPolicy.batchSize(for: negExpiring))

        // Contradictory requested_delta fails closed even when recommended_action == "refill".
        let badDelta = KeyPackagesCountPayload(
            remaining: 80,
            usableCount: 80,
            target: 100,
            lowWatermark: 50,
            requestedDelta: 25,
            refillGeneration: nil,
            recommendedAction: "refill"
        )
        XCTAssertNil(E2eeKeyPackageRefillPolicy.batchSize(for: badDelta))
    }

    func testKeyPackageRefillPolicyBoundedNextCheckInterval() {
        XCTAssertNil(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(nil))
        XCTAssertNil(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(0))
        XCTAssertNil(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(-30))
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(1), 60)
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(60), 60)
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(300), 300)
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(1800), 1800)
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(3600), 3600)
        XCTAssertEqual(E2eeKeyPackageRefillPolicy.boundedNextCheckInterval(86_400), 3600)
    }

    func testPipelineProactivelyRefillsOnRecommendedActionRefillAndHonorsNextCheckHint() throws {
        try makePipelineFixture { client, store, api in
            var countCalls = 0
            var uploadedBatchCounts: [Int] = []
            let clock = Date(timeIntervalSince1970: 1_800_000_000)

            B05FixtureProtocol.handler = { request in
                let route = request.url?.path ?? ""
                if route.hasSuffix("ownership/inventory") {
                    return (200, Data(#"{"version":1,"entries":[],"next_cursor":null}"#.utf8))
                }
                if route.hasSuffix("/count") {
                    countCalls += 1
                    if countCalls == 1 {
                        // Proactive v2 refill: remaining=98 > low_watermark=50, refill_generation=null,
                        // but recommended_action == "refill" due to expiring_count!
                        let json = #"""
                        {
                          "remaining": 98,
                          "usable_count": 98,
                          "expiring_count": 12,
                          "expiry_unknown_count": 0,
                          "earliest_expiry_at": "2027-01-15T00:00:00Z",
                          "target": 100,
                          "low_watermark": 50,
                          "requested_delta": 2,
                          "refill_generation": null,
                          "signer_recovery_required": false,
                          "pool_status": "healthy",
                          "recommended_action": "refill",
                          "next_check_after_seconds": 3600
                        }
                        """#
                        return (200, Data(json.utf8))
                    } else {
                        // Post-refill check: healthy with 24h expiry window -> next_check_after_seconds = 1800
                        let json = #"""
                        {
                          "remaining": 100,
                          "usable_count": 100,
                          "expiring_count": 0,
                          "expiry_unknown_count": 0,
                          "earliest_expiry_at": "2027-01-15T12:00:00Z",
                          "target": 100,
                          "low_watermark": 50,
                          "requested_delta": 0,
                          "refill_generation": null,
                          "signer_recovery_required": false,
                          "pool_status": "healthy",
                          "recommended_action": "none",
                          "next_check_after_seconds": 1800
                        }
                        """#
                        return (200, Data(json.utf8))
                    }
                }
                let body = self.readRequestBody(request)
                let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let kps = try XCTUnwrap(obj["key_packages"] as? [String])
                for kp in kps {
                    _ = try E2eeBytesCodec.decodeCanonicalBase64(kp)
                }
                uploadedBatchCounts.append(kps.count)
                let id = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Ermis-MLS-Upload-Operation"))
                return (200, try JSONSerialization.data(withJSONObject: [
                    "stored": kps.count,
                    "total_remaining": 100,
                    "target": 100,
                    "low_watermark": 50,
                    "requested_delta": 0,
                    "refill_generation": NSNull(),
                    "batch_id": id,
                    "validation_version": 1,
                ]))
            }

            var completedAt: TimeInterval?
            let done = expectation(description: "proactive v2 refill finishes")
            let pipeline = try MlsKeyPackagePipeline(
                api: api,
                store: store,
                assertOwner: {},
                probe: { try client.probeKeyPackageOwnership($0) },
                providerId: { try client.keyPackageUploadProviderId() },
                generate: { id, pid, count in
                    try client.prepareKeyPackageUpload(id: id, scope: store.scope, nativeProviderId: pid, count: count)
                },
                now: { clock },
                completion: { at in
                    completedAt = at
                    done.fulfill()
                }
            )
            pipeline.start(reason: "manual")
            wait(for: [done], timeout: 5)
            withExtendedLifetime(pipeline) {}

            XCTAssertEqual(uploadedBatchCounts, [2], "Proactive recommended_action=refill must generate & upload requested_delta")
            XCTAssertEqual(countCalls, 2)
            XCTAssertNil(try store.read().upload)

            let wakeAt = try XCTUnwrap(completedAt)
            XCTAssertEqual(wakeAt, clock.timeIntervalSince1970 + 1800, accuracy: 1.0)

            // Verify MlsKeyPackageRefillSchedule honors the bounded continuation hint while preserving 60s cooldown.
            var schedule = MlsKeyPackageRefillSchedule()
            XCTAssertTrue(schedule.begin(at: 100))
            schedule.complete(at: 100.5)
            let delay = schedule.wakeDelay(
                requestedAt: wakeAt,
                wallTime: clock.timeIntervalSince1970,
                uptime: 100.5
            )
            XCTAssertEqual(delay, 1800, accuracy: 1.0)
            XCTAssertFalse(schedule.begin(at: 130), "60s monotonic cooldown must remain enforced")
            XCTAssertTrue(schedule.begin(at: 161), "Reactive WS/health wakeup after 60s cooldown must not be blocked by idle 1800s hint")
        }
    }

    func testPipelineBoundsNextCheckHintAndDoesNotDelayLostAckRetry() throws {
        try makePipelineFixture { client, store, api in
            let clock = Date(timeIntervalSince1970: 1_800_000_000)

            // 1. Oversized server hint (99999s) clamps to 3600s when idle.
            B05FixtureProtocol.handler = { request in
                if request.url?.path.hasSuffix("ownership/inventory") == true {
                    return (200, Data(#"{"version":1,"entries":[],"next_cursor":null}"#.utf8))
                }
                return (200, Data(#"{"remaining":100,"usable_count":100,"target":100,"low_watermark":50,"requested_delta":0,"refill_generation":null,"pool_status":"healthy","recommended_action":"none","next_check_after_seconds":99999}"#.utf8))
            }
            var clampedHighAt: TimeInterval?
            let expHigh = expectation(description: "clamped high hint")
            let pHigh = try MlsKeyPackagePipeline(
                api: api, store: store, assertOwner: {},
                probe: { try client.probeKeyPackageOwnership($0) },
                providerId: { try client.keyPackageUploadProviderId() },
                generate: { _, _, _ in XCTFail("healthy idle must not generate"); return [] },
                now: { clock },
                completion: { at in clampedHighAt = at; expHigh.fulfill() }
            )
            pHigh.start(reason: "manual")
            wait(for: [expHigh], timeout: 5)
            withExtendedLifetime(pHigh) {}
            XCTAssertEqual(try XCTUnwrap(clampedHighAt), clock.timeIntervalSince1970 + 3600, accuracy: 1.0)

            // 2. Lost ACK during proactive upload with next_check_after_seconds=3600 MUST retry on ~30s backoff, NOT 3600s!
            B05FixtureProtocol.handler = { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("ownership/inventory") {
                    return (200, Data(#"{"version":1,"entries":[],"next_cursor":null}"#.utf8))
                }
                if path.hasSuffix("/count") {
                    return (200, Data(#"{"remaining":99,"usable_count":99,"expiring_count":5,"target":100,"low_watermark":50,"requested_delta":1,"refill_generation":null,"pool_status":"healthy","recommended_action":"refill","next_check_after_seconds":3600}"#.utf8))
                }
                throw URLError(.networkConnectionLost)
            }
            var lostAckAt: TimeInterval?
            let expLost = expectation(description: "lost ack retry not delayed by 3600s hint")
            let pLost = try MlsKeyPackagePipeline(
                api: api, store: store, assertOwner: {},
                probe: { try client.probeKeyPackageOwnership($0) },
                providerId: { try client.keyPackageUploadProviderId() },
                generate: { id, pid, count in
                    try client.prepareKeyPackageUpload(id: id, scope: store.scope, nativeProviderId: pid, count: count)
                },
                now: { clock },
                completion: { at in lostAckAt = at; expLost.fulfill() }
            )
            pLost.start(reason: "manual")
            wait(for: [expLost], timeout: 5)
            withExtendedLifetime(pLost) {}
            XCTAssertEqual(try XCTUnwrap(lostAckAt), clock.timeIntervalSince1970 + 30, accuracy: 1.0)
            XCTAssertEqual(try store.read().upload?.status, "ready")
        }
    }

    func testPipelineHonorsRotateAndRefillProbeAndRetains403DeviceUnauthorized() throws {
        try makePipelineFixture { client, store, api in
            let clock = Date(timeIntervalSince1970: 1_800_000_000)
            var uploadedCounts: [Int] = []
            B05FixtureProtocol.handler = { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("ownership/inventory") {
                    return (200, Data(#"{"version":1,"entries":[],"next_cursor":null}"#.utf8))
                }
                if path.hasSuffix("/count") {
                    // recovery_required / rotate_and_refill with refill_generation=null -> uploads 1 probe KP.
                    return (200, Data(#"{"remaining":0,"usable_count":0,"expiring_count":0,"expiry_unknown_count":0,"earliest_expiry_at":null,"target":100,"low_watermark":50,"requested_delta":100,"refill_generation":null,"signer_recovery_required":true,"pool_status":"recovery_required","recommended_action":"rotate_and_refill","next_check_after_seconds":60}"#.utf8))
                }
                let body = self.readRequestBody(request)
                let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let kps = try XCTUnwrap(obj["key_packages"] as? [String])
                uploadedCounts.append(kps.count)
                return (403, Data(#"{"reason":"mls_device_unauthorized","message":"Revoked"}"#.utf8))
            }

            let done = expectation(description: "rotate_and_refill hits 403 and retains")
            let pipeline = try MlsKeyPackagePipeline(
                api: api, store: store, assertOwner: {},
                probe: { try client.probeKeyPackageOwnership($0) },
                providerId: { try client.keyPackageUploadProviderId() },
                generate: { id, pid, count in
                    try client.prepareKeyPackageUpload(id: id, scope: store.scope, nativeProviderId: pid, count: count)
                },
                now: { clock },
                completion: { _ in done.fulfill() }
            )
            pipeline.start(reason: "manual")
            wait(for: [done], timeout: 5)
            withExtendedLifetime(pipeline) {}

            XCTAssertEqual(uploadedCounts, [1], "rotate_and_refill must upload single recovery probe KP")
            XCTAssertEqual(try store.read().upload?.status, "retained_device_unauthorized")
        }
    }

    // MARK: - #10 DM `channel_id` Shared Golden Test Vectors

    func testDmChannelIdGoldenTestVectorsMatchBitForBitInBothOrders() throws {
        let h = try makeHarness()
        defer { h.tearDown() }

        let vectors: [(projectId: String, membersA: [String], membersB: [String], expectedChannelId: String)] = [
            (
                projectId: "ec964975-ae84-4a8e-91a1-222ca3aeeef8",
                membersA: [
                    "0x808f5ffc44f4d438d03a96df78a964b5ca14cb8e",
                    "0x7b0b4a57d8c33f0253ad41d6e1b2e71cf877a6dc",
                ],
                membersB: [
                    "0x7b0b4a57d8c33f0253ad41d6e1b2e71cf877a6dc",
                    "0x808f5ffc44f4d438d03a96df78a964b5ca14cb8e",
                ],
                expectedChannelId: "ec964975-ae84-4a8e-91a1-222ca3aeeef8:a5bf6ed56284ea9dd5cb28a86c69919df22f"
            ),
            (
                projectId: "11111111-1111-4111-8111-111111111111",
                membersA: ["user_b", "user_a"],
                membersB: ["user_a", "user_b"],
                expectedChannelId: "11111111-1111-4111-8111-111111111111:eac997e36a35335136a95a0f4c430b0fd6e8"
            ),
            (
                projectId: "22222222-2222-4222-8222-222222222222",
                membersA: ["user_a", "User_B"],
                membersB: ["User_B", "user_a"],
                expectedChannelId: "22222222-2222-4222-8222-222222222222:3f5f2bfb13f45b8ee8dfc0090e960ffb125d"
            ),
        ]

        for (idx, v) in vectors.enumerated() {
            // 1. Direct OpenMLS UniFFI `hashChannelId`
            XCTAssertEqual(
                hashChannelId(projectId: v.projectId, userIds: v.membersA),
                v.expectedChannelId,
                "Vector #\(idx + 1) order A mismatch via open_mls_ios.hashChannelId"
            )
            XCTAssertEqual(
                hashChannelId(projectId: v.projectId, userIds: v.membersB),
                v.expectedChannelId,
                "Vector #\(idx + 1) order B mismatch via open_mls_ios.hashChannelId"
            )

            // 2. `MlsClient.getChannelId`
            XCTAssertEqual(
                h.client.getChannelId(projectId: v.projectId, userIds: v.membersA),
                v.expectedChannelId,
                "Vector #\(idx + 1) order A mismatch via MlsClient"
            )
            XCTAssertEqual(
                h.client.getChannelId(projectId: v.projectId, userIds: v.membersB),
                v.expectedChannelId,
                "Vector #\(idx + 1) order B mismatch via MlsClient"
            )

            // 3. `E2eRepository.hashChannelId` (includes `messaging:` prefix)
            let cidA = h.repo.hashChannelId(projectId: v.projectId, userIds: v.membersA)
            let cidB = h.repo.hashChannelId(projectId: v.projectId, userIds: v.membersB)
            XCTAssertEqual(cidA, cidB)
            XCTAssertEqual(cidA.id, v.expectedChannelId)
            XCTAssertEqual(cidA.rawValue, "messaging:\(v.expectedChannelId)")
        }
    }

    // MARK: - #6 Omit Bootstrap `commit`

    func testEnableEncryptionRequestBodyOmitsCommitWhenNilAndEncodesBase64WhenExplicit() throws {
        let bootstrapBody = EnableEncryptionRequestBody(
            welcome: Data([1, 2]),
            ratchetTree: Data([3, 4]),
            epoch: 0,
            groupInfo: Data([5, 6]),
            welcomeTargetUserIds: ["bob"]
        )
        XCTAssertNil(bootstrapBody.commit)
        let bootstrapJSON = try jsonObject(JSONEncoder.ermis.encode(bootstrapBody))
        XCTAssertFalse(bootstrapJSON.keys.contains("commit"), "B05 #6: bootstrap EnableEncryptionRequestBody MUST omit commit key")
        XCTAssertNil(bootstrapJSON["commit"])
        try assertCanonicalBase64String(bootstrapJSON["welcome"], expectedBytes: [1, 2])
        try assertCanonicalBase64String(bootstrapJSON["ratchet_tree"], expectedBytes: [3, 4])
        try assertCanonicalBase64String(bootstrapJSON["group_info"], expectedBytes: [5, 6])
        XCTAssertEqual(bootstrapJSON["epoch"] as? Int, 0)
        XCTAssertEqual(bootstrapJSON["welcome_target_user_ids"] as? [String], ["bob"])

        // Explicit commit remains supported and encodes canonical Base64 when supplied.
        let explicitBody = EnableEncryptionRequestBody(
            commit: Data([0]),
            welcome: Data([1]),
            ratchetTree: Data([2]),
            epoch: 0,
            groupInfo: Data([3])
        )
        let explicitJSON = try jsonObject(JSONEncoder.ermis.encode(explicitBody))
        try assertCanonicalBase64String(explicitJSON["commit"], expectedBytes: [0])
    }

    func testPersistedBootstrapPayloadsDecodeLegacyAndOmitCommitOnReplay() throws {
        // Legacy pre-B05 persisted enable payload (with commit array) still decodes,
        // and `toRequestBody()` strips `commit` on B05 replay.
        let legacyEnableJSON = #"""
        {
          "commit": [9, 8, 7],
          "welcome": [1, 2],
          "ratchetTree": [3, 4],
          "epoch": 0,
          "groupInfo": [5, 6],
          "welcomeTargetUserIds": ["bob"]
        }
        """#
        let decodedLegacy = try JSONDecoder().decode(
            MlsBootstrapOperationCoordinator.PersistedEnablePayload.self,
            from: Data(legacyEnableJSON.utf8)
        )
        XCTAssertEqual(decodedLegacy.commit, [9, 8, 7])
        let replayedBody = decodedLegacy.toRequestBody()
        XCTAssertNil(replayedBody.commit)
        let wireJSON = try jsonObject(JSONEncoder.ermis.encode(replayedBody))
        XCTAssertFalse(wireJSON.keys.contains("commit"))

        // B05 persisted enable payload without `commit` round-trips cleanly.
        let b05Persisted = MlsBootstrapOperationCoordinator.PersistedEnablePayload(
            body: EnableEncryptionRequestBody(
                welcome: Data([1]),
                ratchetTree: Data([2]),
                epoch: 0,
                groupInfo: Data([3])
            )
        )
        let roundTripped = try JSONDecoder().decode(
            MlsBootstrapOperationCoordinator.PersistedEnablePayload.self,
            from: try JSONEncoder().encode(b05Persisted)
        )
        XCTAssertNil(roundTripped.commit)
        XCTAssertNil(roundTripped.toRequestBody().commit)
    }

    func testCreateE2eeDmOmitsCommitSendsCanonicalMessagingPathAndPeerDecryptsWelcome() throws {
        let h = try makeHarness(userId: "user_a")
        defer { h.tearDown() }

        let bobProvider = Provider()
        let bobIdentity = try Identity(provider: bobProvider, userId: "user_b")
        let bobKpBytes = try XCTUnwrap(try bobIdentity.keyPackages(provider: bobProvider, count: 1).first).toBytes()

        h.api.consumeBatchHandler = { _, cb in
            let obj: [String: Any] = [
                "members": [[
                    "user_id": "user_b",
                    "key_packages": [["key_package": bobKpBytes.base64EncodedString(), "device_id": "bob-dev"]],
                ]],
                "outcomes": [["user_id": "user_b", "outcome": "ok"]],
            ]
            let payload = try! JSONDecoder().decode(
                ConsumeKeyPackagesPayload.self,
                from: try! JSONSerialization.data(withJSONObject: obj)
            )
            cb(.success(payload))
        }

        let projectId = "11111111-1111-4111-8111-111111111111"
        let detail = ChannelEditDetailPayload(
            type: .messaging,
            name: nil,
            description: nil,
            imageURL: nil,
            isPublic: false,
            saveMessage: true,
            members: ["user_a", "user_b"],
            invites: [],
            coolDownDuration: nil,
            filterWords: nil
        )
        let query = ChannelQuery(channelPayload: detail, projectId: projectId, mlsEnabled: true)

        let exp = expectation(description: "create E2EE DM completes")
        var createdError: Error?
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { result in
            if case .failure(let err) = result { createdError = err }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        XCTAssertNil(createdError)

        XCTAssertEqual(h.api.createChannelRequests.count, 1)
        let req = try XCTUnwrap(h.api.createChannelRequests.first)
        // #10: Canonical DM create path has NO channel_id in URL path and puts hashed channel_id in data.channel_id.
        XCTAssertEqual(req.path, "channels/messaging/query")
        let dataObj = try XCTUnwrap(req.bodyJSON["data"] as? [String: Any])
        XCTAssertEqual(
            dataObj["channel_id"] as? String,
            "11111111-1111-4111-8111-111111111111:eac997e36a35335136a95a0f4c430b0fd6e8"
        )
        // #6: `commit` key MUST be omitted from wire JSON.
        XCTAssertFalse(dataObj.keys.contains("commit"), "B05 #6: create E2EE DM MUST omit commit key")
        XCTAssertNil(req.query.channelPayload?.commit)
        // #9: MLS binary fields MUST be canonical padded Base64 strings.
        let welcomeB64 = try XCTUnwrap(dataObj["welcome"] as? String)
        let treeB64 = try XCTUnwrap(dataObj["ratchet_tree"] as? String)
        let giB64 = try XCTUnwrap(dataObj["group_info"] as? String)
        let welcomeData = Data(try E2eeBytesCodec.decodeCanonicalBase64(welcomeB64))
        let treeData = Data(try E2eeBytesCodec.decodeCanonicalBase64(treeB64))
        _ = try E2eeBytesCodec.decodeCanonicalBase64(giB64)

        // Creator's local OpenMLS commit merge MUST remain intact (epoch 0 -> 1) and peer MUST decrypt via Welcome!
        let dmCid = "messaging:11111111-1111-4111-8111-111111111111:eac997e36a35335136a95a0f4c430b0fd6e8"
        let creatorGroup = try h.client.loadGroup(with: dmCid)
        XCTAssertEqual(creatorGroup.epoch(), 1)
        XCTAssertFalse(creatorGroup.hasPendingCommit())

        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: welcomeData,
            ratchetTree: try RatchetTree.fromBytes(data: treeData)
        )
        XCTAssertEqual(bobGroup.epoch(), 1)
        let ciphertext = try creatorGroup.createMessage(
            provider: try XCTUnwrap(h.client.provider),
            sender: try XCTUnwrap(h.client.identity),
            plaintext: Data("hello without bootstrap commit".utf8)
        )
        let decrypted = try bobGroup.processMessage(provider: bobProvider, msg: ciphertext)
        XCTAssertEqual(decrypted.content, Data("hello without bootstrap commit".utf8))
    }

    func testCreateE2eeGatedTopicOmitsCommitAndAdvancesCreatorEpoch() throws {
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        let proj = "11111111-1111-4111-8111-111111111111"
        let parentCid = try ChannelId(cid: "team:\(proj):parent-team")
        let topicCid = try ChannelId(cid: "topic:\(proj):gated-topic-1")

        let bobProvider = Provider()
        let bobIdentity = try Identity(provider: bobProvider, userId: "bob")
        let bobKpBytes = try XCTUnwrap(try bobIdentity.keyPackages(provider: bobProvider, count: 1).first).toBytes()

        h.api.consumeBatchHandler = { _, cb in
            let obj: [String: Any] = [
                "members": [[
                    "user_id": "bob",
                    "key_packages": [["key_package": bobKpBytes.base64EncodedString(), "device_id": "bob-dev"]],
                ]],
                "outcomes": [["user_id": "bob", "outcome": "ok"]],
            ]
            let payload = try! JSONDecoder().decode(
                ConsumeKeyPackagesPayload.self,
                from: try! JSONSerialization.data(withJSONObject: obj)
            )
            cb(.success(payload))
        }

        let detail = ChannelEditDetailPayload(
            cid: topicCid,
            name: "Gated Topic",
            description: nil,
            imageURL: nil,
            isPublic: false,
            saveMessage: true,
            members: ["alice", "bob"],
            invites: [],
            coolDownDuration: nil,
            filterWords: nil,
            gate: true,
            e2eeInviteJoinMode: .welcome
        )
        let query = ChannelQuery(channelPayload: detail, projectId: proj, parentCid: parentCid, mlsEnabled: true)

        let exp = expectation(description: "create gated topic completes")
        var createdError: Error?
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { result in
            if case .failure(let err) = result { createdError = err }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        XCTAssertNil(createdError)

        XCTAssertEqual(h.api.createTopicRequests.count, 1)
        let req = try XCTUnwrap(h.api.createTopicRequests.first)
        let dataObj = try XCTUnwrap(req.bodyJSON["data"] as? [String: Any])
        XCTAssertFalse(dataObj.keys.contains("commit"), "B05 #6: gated topic bootstrap MUST omit commit key")
        XCTAssertEqual(dataObj["gate"] as? Bool, true)
        XCTAssertNotNil(dataObj["group_info"] as? String)
        XCTAssertNotNil(dataObj["ratchet_tree"] as? String)
        XCTAssertEqual(try h.client.loadGroup(with: topicCid.rawValue).epoch(), 1)
    }

    func testEnableEncryptionOmitsCommitAdvancesCreatorEpochAndPeerDecryptsWelcome() throws {
        let h = try makeHarness(userId: "alice")
        defer { h.tearDown() }

        let proj = "11111111-1111-4111-8111-111111111111"
        let teamCid = try ChannelId(cid: "team:\(proj):enable-b05")

        // Seed plaintext channel into in-memory Core Data.
        let seeded = expectation(description: "seed channel")
        h.db.write { session in
            let channel = try session.saveChannel(
                payload: B05MockAPIClient.makeChannelPayload(cid: teamCid, mlsEnabled: false).channel,
                query: nil,
                cache: nil
            )
            channel.mlsEnabled = false
        } completion: { err in
            XCTAssertNil(err)
            seeded.fulfill()
        }
        wait(for: [seeded], timeout: 5)

        let bobProvider = Provider()
        let bobIdentity = try Identity(provider: bobProvider, userId: "bob")
        let bobKpBytes = try XCTUnwrap(try bobIdentity.keyPackages(provider: bobProvider, count: 1).first).toBytes()

        h.api.consumeChannelHandler = { _, cb in
            let obj: [String: Any] = [
                "members": [[
                    "user_id": "bob",
                    "key_packages": [["key_package": bobKpBytes.base64EncodedString(), "device_id": "bob-dev"]],
                ]],
                "outcomes": [["user_id": "bob", "outcome": "ok"]],
            ]
            let payload = try! JSONDecoder().decode(
                ConsumeKeyPackagesPayload.self,
                from: try! JSONSerialization.data(withJSONObject: obj)
            )
            cb(.success(payload))
        }

        let exp = expectation(description: "enableEncryption completes")
        var enableError: Error?
        h.updater.enableEncryption(in: teamCid) { err in
            enableError = err
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        XCTAssertNil(enableError)

        XCTAssertEqual(h.api.enableRequests.count, 1)
        let req = try XCTUnwrap(h.api.enableRequests.first)
        XCTAssertNil(req.body.commit)
        XCTAssertFalse(req.bodyJSON.keys.contains("commit"), "B05 #6: enableEncryption MUST omit commit key")
        let welcomeB64 = try XCTUnwrap(req.bodyJSON["welcome"] as? String)
        let treeB64 = try XCTUnwrap(req.bodyJSON["ratchet_tree"] as? String)
        let giB64 = try XCTUnwrap(req.bodyJSON["group_info"] as? String)
        let welcomeData = Data(try E2eeBytesCodec.decodeCanonicalBase64(welcomeB64))
        let treeData = Data(try E2eeBytesCodec.decodeCanonicalBase64(treeB64))
        _ = try E2eeBytesCodec.decodeCanonicalBase64(giB64)

        // Creator local OpenMLS commit merge MUST advance epoch 0 -> 1 and peer MUST decrypt via Welcome!
        let creatorGroup = try h.client.loadGroup(with: teamCid.rawValue)
        XCTAssertEqual(creatorGroup.epoch(), 1)
        XCTAssertFalse(creatorGroup.hasPendingCommit())

        let bobGroup = try Group.joinWithWelcome(
            provider: bobProvider,
            welcome: welcomeData,
            ratchetTree: try RatchetTree.fromBytes(data: treeData)
        )
        XCTAssertEqual(bobGroup.epoch(), 1)
        let ciphertext = try creatorGroup.createMessage(
            provider: try XCTUnwrap(h.client.provider),
            sender: try XCTUnwrap(h.client.identity),
            plaintext: Data("enabled without commit".utf8)
        )
        let decrypted = try bobGroup.processMessage(provider: bobProvider, msg: ciphertext)
        XCTAssertEqual(decrypted.content, Data("enabled without commit".utf8))
    }

    // MARK: - #9 Base64 Wire Contract Audit

    func testAllOutboundMlsRequestBodiesEncodeCanonicalPaddedBase64AndNeverByteArrays() throws {
        // 1. UploadKeyPackagesRequestBody
        let uploadKP = UploadKeyPackagesRequestBody(keyPackages: [[0, 1, 2], [253, 254, 255]])
        let uploadKPJSON = try jsonObject(JSONEncoder.ermis.encode(uploadKP))
        let kpStrings = try XCTUnwrap(uploadKPJSON["key_packages"] as? [String])
        XCTAssertEqual(kpStrings, ["AAEC", "/f7/"])

        // 2. UploadGroupInfoRequestBody
        let uploadGI = UploadGroupInfoRequestBody(
            groupInfo: Data([10, 20, 30]),
            epoch: 3,
            expected: GiPublicationTarget(groupGeneration: 1, groupId: Data([40, 50]).base64EncodedString())
        )
        let uploadGIJSON = try jsonObject(JSONEncoder.ermis.encode(uploadGI))
        try assertCanonicalBase64String(uploadGIJSON["group_info"], expectedBytes: [10, 20, 30])
        let expectedTarget = try XCTUnwrap(uploadGIJSON["expected"] as? [String: Any])
        try assertCanonicalBase64String(expectedTarget["group_id"], expectedBytes: [40, 50])

        // 3. CompleteMlsRebootstrapRequestBody
        let rebootstrap = CompleteMlsRebootstrapRequestBody(
            operationId: "00000000-0000-4000-8000-000000000001",
            operationKey: "op-key",
            leaseToken: "lease-1",
            expectedGeneration: 0,
            expectedEpoch: 1,
            newGeneration: 1,
            newEpoch: 1,
            membershipVersion: "mv-1",
            groupId: [1, 2, 3],
            groupInfo: [4, 5, 6],
            ratchetTree: [7, 8, 9],
            welcome: [10, 11],
            recipients: []
        )
        let rebootstrapJSON = try jsonObject(JSONEncoder.ermis.encode(rebootstrap))
        try assertCanonicalBase64String(rebootstrapJSON["group_id"], expectedBytes: [1, 2, 3])
        try assertCanonicalBase64String(rebootstrapJSON["group_info"], expectedBytes: [4, 5, 6])
        try assertCanonicalBase64String(rebootstrapJSON["ratchet_tree"], expectedBytes: [7, 8, 9])
        try assertCanonicalBase64String(rebootstrapJSON["welcome"], expectedBytes: [10, 11])

        // 4. Live group mutations KEEP `commit` REQUIRED as canonical Base64 strings.
        let addMembers = AddMembersRequestBody(
            addMembers: ["bob"],
            commit: Data([1, 1, 1]),
            welcome: Data([2, 2]),
            ratchetTree: Data([3, 3, 3, 3]),
            epoch: 2,
            groupInfo: Data([4]),
            groupGeneration: 1,
            groupId: Data([5, 6])
        )
        let addJSON = try jsonObject(JSONEncoder.ermis.encode(addMembers))
        try assertCanonicalBase64String(addJSON["commit"], expectedBytes: [1, 1, 1])
        try assertCanonicalBase64String(addJSON["welcome"], expectedBytes: [2, 2])
        try assertCanonicalBase64String(addJSON["ratchet_tree"], expectedBytes: [3, 3, 3, 3])
        try assertCanonicalBase64String(addJSON["group_info"], expectedBytes: [4])
        try assertCanonicalBase64String(addJSON["group_id"], expectedBytes: [5, 6])

        let removeMembers = RemoveMembersRequestBody(
            removeMembers: ["bob"],
            selfRemove: false,
            commit: Data([7, 8]),
            epoch: 3,
            groupInfo: Data([9, 10]),
            groupGeneration: 1,
            groupId: Data([11])
        )
        let removeJSON = try jsonObject(JSONEncoder.ermis.encode(removeMembers))
        try assertCanonicalBase64String(removeJSON["commit"], expectedBytes: [7, 8])
        try assertCanonicalBase64String(removeJSON["group_info"], expectedBytes: [9, 10])
        try assertCanonicalBase64String(removeJSON["group_id"], expectedBytes: [11])

        let eviction = CommitEvictionRequestBody(
            targetUserIds: ["bob"],
            commit: Data([12, 13, 14]),
            groupInfo: Data([15, 16]),
            epoch: 4,
            groupGeneration: 1,
            groupIdData: Data([17, 18])
        )
        let evictionJSON = try jsonObject(JSONEncoder.ermis.encode(eviction))
        try assertCanonicalBase64String(evictionJSON["commit"], expectedBytes: [12, 13, 14])
        try assertCanonicalBase64String(evictionJSON["group_info"], expectedBytes: [15, 16])
        try assertCanonicalBase64String(evictionJSON["group_id"], expectedBytes: [17, 18])

        let extJoin = ExternalJoinRequestBody(
            commit: Data([19, 20]),
            epoch: 5,
            groupInfo: Data([21, 22, 23]),
            operationId: "00000000-0000-4000-8000-000000000002",
            groupGeneration: 1,
            groupId: Data([24, 25])
        )
        let extJoinJSON = try jsonObject(JSONEncoder.ermis.encode(extJoin))
        try assertCanonicalBase64String(extJoinJSON["commit"], expectedBytes: [19, 20])
        try assertCanonicalBase64String(extJoinJSON["group_info"], expectedBytes: [21, 22, 23])
        try assertCanonicalBase64String(extJoinJSON["group_id"], expectedBytes: [24, 25])

        let ban = BanMembersRequestBody(
            banMembers: ["bob"],
            commit: Data([26]),
            epoch: 6,
            groupInfo: Data([27, 28]),
            groupGeneration: 1,
            groupId: Data([29, 30])
        )
        let banJSON = try jsonObject(JSONEncoder.ermis.encode(ban))
        try assertCanonicalBase64String(banJSON["commit"], expectedBytes: [26])
        try assertCanonicalBase64String(banJSON["group_info"], expectedBytes: [27, 28])
        try assertCanonicalBase64String(banJSON["group_id"], expectedBytes: [29, 30])

        // 5. MlsOwnershipMissing (`key_package_ref`)
        let refBytes = [UInt8](0..<32)
        let missing = MlsOwnershipMissing(id: "00000000-0000-4000-8000-000000000003", key_package_ref: Data(refBytes))
        let missingJSON = try jsonObject(JSONEncoder.ermis.encode(missing))
        try assertCanonicalBase64String(missingJSON["key_package_ref"], expectedBytes: refBytes)

        // 6. MessageRequestBody (`mls_ciphertext`)
        let msg = MessageRequestBody(
            id: "msg-1",
            user: UserRequestBody(id: "alice", name: nil, imageURL: nil),
            text: "",
            encryptedData: [31, 32, 33]
        )
        let msgJSON = try jsonObject(JSONEncoder.ermis.encode(msg))
        try assertCanonicalBase64String(msgJSON["mls_ciphertext"], expectedBytes: [31, 32, 33])

        // 7. Archive / Vault wire helper (`E2eeArchiveWire.bytes`)
        let vaultWire = E2eeArchiveWire.object(["vault_bytes": .bytes(Data([34, 35, 36]))])
        let vaultJSON = try jsonObject(JSONEncoder().encode(vaultWire))
        try assertCanonicalBase64String(vaultJSON["vault_bytes"], expectedBytes: [34, 35, 36])

        // 8. ChannelEditDetailPayload bootstrap omits `commit` and encodes Base64 for remaining MLS blobs.
        var createDetail = ChannelEditDetailPayload(
            type: .team,
            name: "B05 Team",
            members: ["alice", "bob"]
        )
        createDetail.commit = nil
        createDetail.welcome = [40, 41]
        createDetail.ratchetTree = [42, 43, 44]
        createDetail.groupInfo = [45]
        createDetail.epoch = 0
        createDetail.mlsEnabled = true
        let createJSON = try jsonObject(JSONEncoder.ermis.encode(createDetail))
        XCTAssertFalse(createJSON.keys.contains("commit"))
        try assertCanonicalBase64String(createJSON["welcome"], expectedBytes: [40, 41])
        try assertCanonicalBase64String(createJSON["ratchet_tree"], expectedBytes: [42, 43, 44])
        try assertCanonicalBase64String(createJSON["group_info"], expectedBytes: [45])
    }

    func testHttpHeaderAndWebSocketQueryAdvertiseBase64WireFormat() throws {
        let encoder = DefaultRequestEncoder(
            baseURL: URL(string: "https://bellboy.example")!,
            authURL: URL(string: "https://auth.example")!,
            stickerURL: URL(string: "https://stickers.example")!,
            apiKey: APIKey("b05-key")
        )
        let capReq = try encoder.encodeRequest(for: Endpoint<ServerCapabilitiesPayload>.serverCapabilities())
        XCTAssertEqual(capReq.value(forHTTPHeaderField: "X-Ermis-E2EE-Bytes"), "base64")
        let syncReq = try encoder.encodeRequest(
            for: Endpoint<EmptyResponse>(path: .sync, method: .get, needToken: false)
        )
        XCTAssertEqual(syncReq.value(forHTTPHeaderField: "X-Ermis-E2EE-Bytes"), "base64")

        let wsEndpoint: Endpoint<EmptyResponse> = .webSocketConnect(
            userInfo: UserInfo(id: "alice"),
            token: nil,
            deviceId: "dev-1",
            apiKey: "b05-key"
        )
        let wsQueryJSON = try jsonObject(JSONEncoder.ermis.encode(AnyEncodable(wsEndpoint.query!)))
        XCTAssertEqual(wsQueryJSON["e2ee_bytes"] as? String, "base64")
    }
}
