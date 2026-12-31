//
// Copyright 2025 Ermis Inc.
//

import CoreData
import XCTest
@testable import ErmisChat
import open_mls_ios

/// Verifies `uhm-021` Option B2 alignment in `external/ios/ermis-ios-sdk`:
/// - `createChannel` (`mls_enabled=true`, `epoch == 0`): 0-KP recipients do not fail creation;
///   creator stages a solo `selfUpdate` commit (`epoch 0 -> 1`) with non-empty `ratchet_tree` +
///   `group_info` and omitted `welcome` so 0-KP recipients External Join upon accept.
/// - `createChannel` with partial KPs (>= 1 recipient has KP, another has 0 KPs): sends real
///   `welcome` for KP-holding leaves while keeping 0-KP recipients in `members`.
/// - `addMembers` on an E2EE channel when ALL targets have 0 KPs: omits all 5 MLS fields
///   (membership-only `add_members`) without mutating local MLS epoch.
/// - `addMembers` on an E2EE channel with partial KPs: sends full 5-field MLS bundle + all targets.
final class E2eeOptionB2DeferredJoinTests: XCTestCase {
    private final class SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class MockOptionB2APIClient: APIClient {
        let lock = NSLock()
        var consumeBatchCount = 0
        var createChannelCount = 0
        var addMembersCount = 0
        var lastCreateChannelJSON: [String: Any]?
        var lastAddMembersJSON: [String: Any]?
        var lastSubmittedGroupInfo: Data?

        var keyPackagesBatchResponseJSON: Data = Data("{\"members\":[]}".utf8)
        var createChannelResponseJSON: Data?
        var rosterChannelResponseJSON: Data?

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            switch endpoint.path {
            case .consumeKeyPackagesBatch:
                lock.lock()
                consumeBatchCount += 1
                let json = keyPackagesBatchResponseJSON
                lock.unlock()
                do {
                    let decoded = try JSONDecoder().decode(Response.self, from: json)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            case .createChannel:
                let encodedBody = endpoint.body.flatMap { try? JSONEncoder.default.encode(AnyEncodable($0)) }
                let bodyDict = encodedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                lock.lock()
                createChannelCount += 1
                lastCreateChannelJSON = bodyDict
                if let q = endpoint.body as? ChannelQuery,
                   let giBytes = q.channelPayload?.groupInfo {
                    lastSubmittedGroupInfo = Data(giBytes)
                }
                let json = createChannelResponseJSON
                lock.unlock()
                guard let json else {
                    completion(.failure(ClientError.Unexpected("Missing createChannelResponseJSON")))
                    return
                }
                do {
                    let decoded = try JSONDecoder.default.decode(Response.self, from: json)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            case .getGroupInfo(let cid):
                lock.lock()
                let submittedGi = lastSubmittedGroupInfo
                lock.unlock()
                guard let submittedGi else {
                    completion(.failure(ClientError.Unexpected("Missing submitted GroupInfo")))
                    return
                }
                do {
                    let obj: [String: Any] = [
                        "channel": [
                            "id": cid.id,
                            "type": cid.type.rawValue,
                            "cid": cid.rawValue,
                            "mls_enabled": true,
                            "created_at": "2026-12-17T00:00:00.000Z",
                            "updated_at": "2026-12-17T00:00:00.000Z"
                        ],
                        "group_info": submittedGi.base64EncodedString(),
                        "epoch": 1,
                        "hash": "sha256-option-b2",
                        "is_stale": false,
                        "group_generation": 0,
                        "group_id": NSNull()
                    ]
                    let data = try JSONSerialization.data(withJSONObject: obj)
                    let decoded = try JSONDecoder.ermis.decode(Response.self, from: data)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            case .updateChannel:
                lock.lock()
                let json = rosterChannelResponseJSON
                lock.unlock()
                guard let json else {
                    completion(.failure(ClientError.Unexpected("Missing rosterChannelResponseJSON")))
                    return
                }
                do {
                    let decoded = try JSONDecoder.default.decode(Response.self, from: json)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            case .channelUpdate:
                let encodedBody = endpoint.body.flatMap { try? JSONEncoder.default.encode(AnyEncodable($0)) }
                let bodyDict = encodedBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                lock.lock()
                addMembersCount += 1
                lastAddMembersJSON = bodyDict
                lock.unlock()
                do {
                    let decoded = try JSONDecoder().decode(Response.self, from: Data("{}".utf8))
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            default:
                completion(.failure(ClientError.Unexpected("Unexpected endpoint \(endpoint.path)")))
            }
        }
    }

    private struct Harness {
        let root: URL
        let defaults: UserDefaults
        let client: MlsClient
        let database: DatabaseContainer
        let api: MockOptionB2APIClient
        let repo: E2eRepository
        let updater: ChannelUpdater
    }

    private func makeHarness(currentUserId: String = "user-a") throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("option-b2-test-\(UUID().uuidString)")
        let suite = "option-b2-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: SecureStore())
        let client = MlsClient(storageFolderURL: root, deviceIdStore: store, userDefaults: defaults)
        try client.setup(with: currentUserId)

        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let base = try XCTUnwrap(URL(string: "https://example.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = MockOptionB2APIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        let repo = E2eRepository(
            database: database,
            eventNotificationCenter: EventNotificationCenter(database: database),
            mlsClient: client,
            apiClient: api
        )
        let updater = ChannelUpdater(
            channelRepository: ChannelRepository(database: database, apiClient: api),
            callRepository: CallRepository(apiClient: api),
            e2eRepository: repo,
            paginationStateHandler: MessagesPaginationStateHandler(),
            database: database,
            apiClient: api
        )
        return Harness(root: root, defaults: defaults, client: client, database: database, api: api, repo: repo, updater: updater)
    }

    private func makeKeyPackageBytes(userId: String) throws -> [UInt8] {
        let provider = Provider()
        let identity = try Identity(provider: provider, userId: userId)
        let kp = try identity.keyPackage(provider: provider)
        return try [UInt8](kp.toBytes())
    }

    private func channelResponseJSON(cid: ChannelId, mlsEnabled: Bool = true, memberIds: [String] = ["user-a"]) throws -> Data {
        let members = memberIds.map { uid -> [String: Any] in
            [
                "user_id": uid,
                "channel_role": uid == "user-a" ? "owner" : "pending",
                "user": ["id": uid, "project_id": cid.projectId]
            ]
        }
        let dict: [String: Any] = [
            "channel": [
                "id": cid.id,
                "type": cid.type.rawValue,
                "cid": cid.rawValue,
                "mls_enabled": mlsEnabled,
                "created_at": "2026-12-17T00:00:00.000Z",
                "updated_at": "2026-12-17T00:00:00.000Z",
                "members": members,
                "member_count": members.count
            ],
            "messages": [],
            "read": []
        ]
        return try JSONSerialization.data(withJSONObject: dict)
    }

    func testCreateE2eeChannelWithZeroKeyPackagesCommitsSoloEpochAndOmitsWelcome() throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.root) }

        let cid = try ChannelId(cid: "team:proj:solo-b2-\(UUID().uuidString)")
        h.api.keyPackagesBatchResponseJSON = Data("{\"members\":[]}".utf8)
        h.api.createChannelResponseJSON = try channelResponseJSON(cid: cid, mlsEnabled: true, memberIds: ["user-a", "user-b"])

        let detail = ChannelEditDetailPayload(
            cid: cid,
            name: "Option B2 Group",
            description: nil,
            imageURL: nil,
            isPublic: false,
            saveMessage: true,
            members: ["user-a", "user-b"],
            invites: [],
            coolDownDuration: nil,
            filterWords: nil
        )
        let query = ChannelQuery(channelPayload: detail, projectId: "proj", mlsEnabled: true)

        let exp = expectation(description: "createChannel with 0 KPs succeeds")
        var returnedError: Error?
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { result in
            if case .failure(let error) = result {
                returnedError = error
            }
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        XCTAssertNil(returnedError, "Expected 0-KP E2EE createChannel to succeed, got: \(String(describing: returnedError))")
        XCTAssertEqual(h.api.consumeBatchCount, 1)
        XCTAssertEqual(h.api.createChannelCount, 1)

        let dataObj = try XCTUnwrap(h.api.lastCreateChannelJSON?["data"] as? [String: Any])
        XCTAssertEqual(dataObj["mls_enabled"] as? Bool, true)
        XCTAssertEqual(dataObj["epoch"] as? Int, 0)
        XCTAssertNil(dataObj["welcome"], "welcome must be omitted on solo 0-KP createChannel")
        XCTAssertNil(dataObj["commit"], "B05 #6: bootstrap commit must be omitted on createChannel")
        XCTAssertNotNil(dataObj["ratchet_tree"], "ratchet_tree must be present for External Join")
        XCTAssertNotNil(dataObj["group_info"], "group_info must be present for External Join")
        let members = Set((dataObj["members"] as? [String]) ?? [])
        XCTAssertEqual(members, ["user-a", "user-b"], "0-KP recipient must stay in members as Pending invite")

        let group = try h.client.loadGroup(with: cid.rawValue)
        XCTAssertEqual(group.epoch(), 1, "Creator must merge solo commit from epoch 0 -> 1 on ACK")
    }

    func testCreateE2eeChannelWithPartialKeyPackagesSendsWelcomeAndKeepsZeroKpMember() throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.root) }

        let cid = try ChannelId(cid: "team:proj:partial-b2-\(UUID().uuidString)")
        let userBKp = try makeKeyPackageBytes(userId: "user-b")
        let kpDict: [String: Any] = [
            "members": [
                [
                    "user_id": "user-b",
                    "key_packages": [
                        ["key_package": userBKp, "device_id": "dev-b1"]
                    ]
                ]
            ]
        ]
        h.api.keyPackagesBatchResponseJSON = try JSONSerialization.data(withJSONObject: kpDict)
        h.api.createChannelResponseJSON = try channelResponseJSON(
            cid: cid,
            mlsEnabled: true,
            memberIds: ["user-a", "user-b", "user-c"]
        )

        let detail = ChannelEditDetailPayload(
            cid: cid,
            name: "Partial KP Group",
            description: nil,
            imageURL: nil,
            isPublic: false,
            saveMessage: true,
            members: ["user-a", "user-b", "user-c"],
            invites: [],
            coolDownDuration: nil,
            filterWords: nil
        )
        let query = ChannelQuery(channelPayload: detail, projectId: "proj", mlsEnabled: true)

        let exp = expectation(description: "createChannel with partial KPs succeeds")
        var returnedError: Error?
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { result in
            if case .failure(let error) = result {
                returnedError = error
            }
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        XCTAssertNil(returnedError)

        let dataObj = try XCTUnwrap(h.api.lastCreateChannelJSON?["data"] as? [String: Any])
        XCTAssertEqual(dataObj["epoch"] as? Int, 0)
        XCTAssertNotNil(dataObj["welcome"], "Partial KP createChannel must include real welcome for KP-holding recipients")
        XCTAssertNotNil(dataObj["ratchet_tree"])
        XCTAssertNotNil(dataObj["group_info"])
        let members = Set((dataObj["members"] as? [String]) ?? [])
        XCTAssertEqual(members, ["user-a", "user-b", "user-c"])

        let group = try h.client.loadGroup(with: cid.rawValue)
        XCTAssertEqual(group.epoch(), 1)
    }

    func testAddMembersOnE2eeChannelWithZeroKeyPackagesOmitsAllMlsFieldsAndKeepsEpoch() throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.root) }

        let cid = try ChannelId(cid: "team:proj:add-zero-kp-\(UUID().uuidString)")
        // Seed an operational epoch-1 local group (creator alone after solo create)
        let (_, _, _, _) = try h.repo.createChannelMlsBundle(for: cid, memberKeypackages: [])
        try h.repo.mergePendingCommit(in: cid)
        XCTAssertEqual(try h.client.loadGroup(with: cid.rawValue).epoch(), 1)

        h.api.rosterChannelResponseJSON = try channelResponseJSON(cid: cid, mlsEnabled: true, memberIds: ["user-a"])
        h.api.keyPackagesBatchResponseJSON = Data("{\"members\":[]}".utf8)

        let exp = expectation(description: "0-KP addMembers succeeds membership-only")
        var returnedError: Error?
        h.updater.addMembers(cid: cid, isMlsEnabled: true, userIds: ["user-never-signed-in"]) { error in
            returnedError = error
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        XCTAssertNil(returnedError, "0-KP addMembers must succeed without failing KP coverage")
        XCTAssertEqual(h.api.consumeBatchCount, 1)
        XCTAssertEqual(h.api.addMembersCount, 1)

        let body = try XCTUnwrap(h.api.lastAddMembersJSON)
        XCTAssertEqual(Set((body["add_members"] as? [String]) ?? []), ["user-never-signed-in"])
        XCTAssertNil(body["commit"], "commit must be omitted on 0-KP add_members")
        XCTAssertNil(body["welcome"], "welcome must be omitted on 0-KP add_members")
        XCTAssertNil(body["ratchet_tree"], "ratchet_tree must be omitted on 0-KP add_members")
        XCTAssertNil(body["group_info"], "group_info must be omitted on 0-KP add_members")
        XCTAssertNil(body["epoch"], "epoch must be omitted on 0-KP add_members")

        let groupAfter = try h.client.loadGroup(with: cid.rawValue)
        XCTAssertEqual(groupAfter.epoch(), 1, "0-KP add_members must NOT mutate MLS epoch")
        XCTAssertFalse(groupAfter.hasPendingCommit())
    }

    func testAddMembersOnE2eeChannelWithPartialKeyPackagesSendsFullMlsBundleAndAdvancesEpoch() throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.root) }

        let cid = try ChannelId(cid: "team:proj:add-partial-kp-\(UUID().uuidString)")
        let (_, _, _, _) = try h.repo.createChannelMlsBundle(for: cid, memberKeypackages: [])
        try h.repo.mergePendingCommit(in: cid)
        XCTAssertEqual(try h.client.loadGroup(with: cid.rawValue).epoch(), 1)

        h.api.rosterChannelResponseJSON = try channelResponseJSON(cid: cid, mlsEnabled: true, memberIds: ["user-a"])
        let userBKp = try makeKeyPackageBytes(userId: "user-b")
        let kpDict: [String: Any] = [
            "members": [
                [
                    "user_id": "user-b",
                    "key_packages": [
                        ["key_package": userBKp, "device_id": "dev-b1"]
                    ]
                ]
            ]
        ]
        h.api.keyPackagesBatchResponseJSON = try JSONSerialization.data(withJSONObject: kpDict)

        let exp = expectation(description: "partial-KP addMembers succeeds with MLS bundle")
        var returnedError: Error?
        h.updater.addMembers(cid: cid, isMlsEnabled: true, userIds: ["user-b", "user-c-no-kp"]) { error in
            returnedError = error
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        XCTAssertNil(returnedError)
        XCTAssertEqual(h.api.addMembersCount, 1)

        let body = try XCTUnwrap(h.api.lastAddMembersJSON)
        XCTAssertEqual(Set((body["add_members"] as? [String]) ?? []), ["user-b", "user-c-no-kp"])
        XCTAssertNotNil(body["commit"])
        XCTAssertNotNil(body["welcome"])
        XCTAssertNotNil(body["ratchet_tree"])
        XCTAssertNotNil(body["group_info"])
        XCTAssertEqual(body["epoch"] as? Int, 1)

        let groupAfter = try h.client.loadGroup(with: cid.rawValue)
        XCTAssertEqual(groupAfter.epoch(), 2, "Partial-KP add_members must merge commit from epoch 1 -> 2 on ACK")
    }
}
