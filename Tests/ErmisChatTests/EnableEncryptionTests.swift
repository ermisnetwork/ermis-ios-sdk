import XCTest
@testable import ErmisChat
import open_mls_ios
import CoreData

final class EnableEncryptionTests: XCTestCase {
    private final class SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class MockEnableAPIClient: APIClient {
        let lock = NSLock()
        var consumeKeyPackagesCount = 0
        var consumeKeyPackagesBatchCount = 0
        var enableEncryptionCount = 0
        var createChannelCount = 0
        var lastEnableBody: EnableEncryptionRequestBody?

        var keyPackagesResponseJSON: Data?
        var enableEncryptionError: Error?
        var createChannelResponseJSON: Data?

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            switch endpoint.path {
            case .consumeKeyPackages:
                lock.lock()
                consumeKeyPackagesCount += 1
                let json = keyPackagesResponseJSON
                lock.unlock()
                guard let json else {
                    completion(.failure(ClientError.Unexpected("Missing keyPackagesResponseJSON")))
                    return
                }
                do {
                    let decoded = try JSONDecoder().decode(Response.self, from: json)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            case .consumeKeyPackagesBatch:
                lock.lock()
                consumeKeyPackagesBatchCount += 1
                let json = keyPackagesResponseJSON
                lock.unlock()
                guard let json else {
                    completion(.failure(ClientError.Unexpected("Missing keyPackagesResponseJSON")))
                    return
                }
                do {
                    let decoded = try JSONDecoder().decode(Response.self, from: json)
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            case .enableEncryption:
                lock.lock()
                enableEncryptionCount += 1
                lastEnableBody = endpoint.body as? EnableEncryptionRequestBody
                let err = enableEncryptionError
                lock.unlock()
                if let err {
                    completion(.failure(err))
                    return
                }
                do {
                    let decoded = try JSONDecoder().decode(Response.self, from: Data("{}".utf8))
                    completion(.success(decoded))
                } catch {
                    completion(.failure(error))
                }

            case .createChannel:
                lock.lock()
                createChannelCount += 1
                let json = createChannelResponseJSON
                lock.unlock()
                guard let json else {
                    completion(.failure(ClientError.Unexpected("Missing createChannelResponseJSON")))
                    return
                }
                do {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    let decoded = try decoder.decode(Response.self, from: json)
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
        let api: MockEnableAPIClient
        let repo: E2eRepository
        let updater: ChannelUpdater
        let cid: ChannelId
    }

    private func makeHarness(
        cidString: String = "messaging:proj:\(UUID().uuidString)",
        currentUserId: String = "user-a",
        seedChannel: ((ChannelDTO, NSManagedObjectContext) -> Void)? = nil
    ) throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("enable-e2ee-test-\(UUID().uuidString)")
        let suite = "enable-e2ee-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: SecureStore())
        let client = MlsClient(storageFolderURL: root, deviceIdStore: store, userDefaults: defaults)
        try client.setup(with: currentUserId)

        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let cid = try ChannelId(cid: cidString)
        if let seedChannel {
            try database.writableContext.performAndWait {
                let context = database.writableContext
                let dto = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: context) as! ChannelDTO
                let now = Date().bridgeDate
                dto.cid = cid.rawValue
                dto.typeRawValue = cid.type.rawValue
                dto.createdAt = now
                dto.updatedAt = now
                dto.mlsEnabled = false
                dto.mlsEpoch = 0
                seedChannel(dto, context)
                try context.save()
            }
            database.viewContext.performAndWait {
                database.viewContext.refreshAllObjects()
            }
        }

        let base = try XCTUnwrap(URL(string: "https://example.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = MockEnableAPIClient(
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
        return Harness(root: root, defaults: defaults, client: client, database: database, api: api, repo: repo, updater: updater, cid: cid)
    }

    private func insertMember(
        in context: NSManagedObjectContext,
        channel: ChannelDTO,
        userId: String,
        role: MemberRole,
        isBlocked: Bool = false,
        asMembership: Bool = false
    ) {
        let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: context) as! UserDTO
        user.projectId = "proj"
        user.id = userId + "proj"
        user.setValue(false, forKey: "isOnline")
        user.setValue([String](), forKey: "teams")
        let member = NSEntityDescription.insertNewObject(forEntityName: "MemberDTO", into: context) as! MemberDTO
        member.setValue(channel.cid + userId, forKey: "id")
        member.channelRoleRaw = role.rawValue
        member.isBlocked = isBlocked
        member.user = user
        member.channel = channel
        channel.members.insert(member)
        if asMembership {
            channel.membership = member
        }
    }

    private func makeKeyPackageBytes(userId: String) throws -> [UInt8] {
        let provider = Provider()
        let identity = try Identity(provider: provider, userId: userId)
        let kp = try identity.keyPackage(provider: provider)
        return try [UInt8](kp.toBytes())
    }

    func testEnableEncryptionCompletesExactlyOnceAndPersistsMlsState() throws {
        let h = try makeHarness { channel, session in
            self.insertMember(in: session, channel: channel, userId: "user-a", role: .owner, asMembership: true)
            self.insertMember(in: session, channel: channel, userId: "user-b", role: .owner)
        }
        defer { try? FileManager.default.removeItem(at: h.root) }

        let peerKpBytes = try makeKeyPackageBytes(userId: "user-b")
        let payloadDict: [String: Any] = [
            "members": [
                [
                    "user_id": "user-b",
                    "key_packages": [
                        ["key_package": peerKpBytes, "device_id": "peer-dev-1"]
                    ]
                ]
            ],
            "outcomes": [
                ["user_id": "user-b", "outcome": "ok"]
            ]
        ]
        h.api.keyPackagesResponseJSON = try JSONSerialization.data(withJSONObject: payloadDict)

        let exp = expectation(description: "enableEncryption completes once")
        exp.expectedFulfillmentCount = 1
        exp.assertForOverFulfill = true

        var callbackCount = 0
        var receivedError: Error?
        let lock = NSLock()
        h.updater.enableEncryption(in: h.cid) { error in
            lock.lock()
            callbackCount += 1
            receivedError = error
            lock.unlock()
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        // Wait briefly to confirm no stray duplicate callback arrives.
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(callbackCount, 1, "enableEncryption must invoke completion exactly once")
        XCTAssertNil(receivedError)
        XCTAssertEqual(h.api.consumeKeyPackagesCount, 1)
        XCTAssertEqual(h.api.enableEncryptionCount, 1)
        XCTAssertEqual(h.api.lastEnableBody?.epoch, 0)
        XCTAssertFalse(h.api.lastEnableBody?.welcome.isEmpty ?? true)

        let group = try h.client.loadGroup(with: h.cid.rawValue)
        XCTAssertEqual(group.epoch(), 1)

        var persistedEnabled = false
        var persistedEpoch = 0
        var persistedFirstEpoch: Int?
        var persistedEnabledAt: DBDate?
        h.database.viewContext.performAndWait {
            if let dto = ChannelDTO.load(cid: h.cid, context: h.database.viewContext) {
                persistedEnabled = dto.mlsEnabled
                persistedEpoch = dto.mlsEpoch
                persistedFirstEpoch = dto.mlsFirstDecryptableEpoch?.intValue
                persistedEnabledAt = dto.mlsEnabledAt
            }
        }
        XCTAssertTrue(persistedEnabled)
        XCTAssertEqual(persistedEpoch, 1)
        XCTAssertEqual(persistedFirstEpoch, 1)
        XCTAssertNotNil(persistedEnabledAt)
    }

    func testEnableEncryptionFailsWhenRecipientMissingKeyPackageDespiteSelfSiblingKP() throws {
        let h = try makeHarness { channel, session in
            self.insertMember(in: session, channel: channel, userId: "user-a", role: .owner, asMembership: true)
            self.insertMember(in: session, channel: channel, userId: "user-b", role: .owner)
        }
        defer { try? FileManager.default.removeItem(at: h.root) }

        // Only creator's other device has a KP; recipient user-b has 0 KPs.
        let selfOtherDeviceKp = try makeKeyPackageBytes(userId: "user-a")
        let payloadDict: [String: Any] = [
            "members": [
                [
                    "user_id": "user-a",
                    "key_packages": [
                        ["key_package": selfOtherDeviceKp, "device_id": "self-dev-2"]
                    ]
                ]
            ],
            "outcomes": [
                ["user_id": "user-a", "outcome": "ok"],
                ["user_id": "user-b", "outcome": "missing"]
            ]
        ]
        h.api.keyPackagesResponseJSON = try JSONSerialization.data(withJSONObject: payloadDict)

        let exp = expectation(description: "fails due to missing recipient KP")
        var receivedError: Error?
        h.updater.enableEncryption(in: h.cid) { error in
            receivedError = error
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        XCTAssertNotNil(receivedError)
        XCTAssertEqual(h.api.consumeKeyPackagesCount, 1)
        XCTAssertEqual(h.api.enableEncryptionCount, 0, "Must not call /enable when a recipient lacks KeyPackages")
    }

    func testEnableEncryptionPrechecksRejectPendingRejectedBlockedAndNonOwnerWithoutNetwork() throws {
        let cases: [(String, MemberRole, MemberRole, Bool)] = [
            ("pending-peer", .owner, .pending, false),
            ("rejected-peer", .owner, MemberRole(rawValue: "rejected"), false),
            ("skipped-peer", .owner, MemberRole(rawValue: "skipped"), false),
            ("blocked-dm", .owner, .owner, true),
            ("moderator-group", .moderator, .member, false)
        ]

        for (label, myRole, peerRole, isBlocked) in cases {
            let h = try makeHarness { channel, session in
                self.insertMember(in: session, channel: channel, userId: "user-a", role: myRole, isBlocked: isBlocked, asMembership: true)
                self.insertMember(in: session, channel: channel, userId: "user-b", role: peerRole)
            }
            defer { try? FileManager.default.removeItem(at: h.root) }

            let exp = expectation(description: "precheck rejects \(label)")
            var receivedError: Error?
            h.updater.enableEncryption(in: h.cid) { error in
                receivedError = error
                exp.fulfill()
            }
            wait(for: [exp], timeout: 3)
            XCTAssertNotNil(receivedError, "Expected precheck rejection for \(label)")
            XCTAssertEqual(h.api.consumeKeyPackagesCount, 0, "Must not consume KeyPackages for \(label)")
            XCTAssertEqual(h.api.enableEncryptionCount, 0, "Must not call /enable for \(label)")
        }
    }

    func testEnableEncryptionFailurePreservesServerErrorAndClearsPendingCommit() throws {
        let h = try makeHarness { channel, session in
            self.insertMember(in: session, channel: channel, userId: "user-a", role: .owner, asMembership: true)
            self.insertMember(in: session, channel: channel, userId: "user-b", role: .owner)
        }
        defer { try? FileManager.default.removeItem(at: h.root) }

        let peerKpBytes = try makeKeyPackageBytes(userId: "user-b")
        let payloadDict: [String: Any] = [
            "members": [
                [
                    "user_id": "user-b",
                    "key_packages": [
                        ["key_package": peerKpBytes, "device_id": "peer-dev-1"]
                    ]
                ]
            ]
        ]
        h.api.keyPackagesResponseJSON = try JSONSerialization.data(withJSONObject: payloadDict)
        h.api.enableEncryptionError = ClientError.Unexpected("Simulated server 400")

        let exp = expectation(description: "enableEncryption returns server error")
        var receivedError: Error?
        h.updater.enableEncryption(in: h.cid) { error in
            receivedError = error
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        XCTAssertTrue(String(describing: receivedError).contains("Simulated server 400"))
        let group = try h.client.loadGroup(with: h.cid.rawValue)
        XCTAssertEqual(group.epoch(), 0, "Failed /enable must not merge pending commit")
    }

    func testCreateE2eeChannelClearsPendingCommitWhenServerReturnsExistingNonE2eeChannel() throws {
        let h = try makeHarness(cidString: "messaging:proj:\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: h.root) }

        let peerKpBytes = try makeKeyPackageBytes(userId: "user-b")
        let kpDict: [String: Any] = [
            "members": [
                [
                    "user_id": "user-b",
                    "key_packages": [
                        ["key_package": peerKpBytes, "device_id": "peer-dev-1"]
                    ]
                ]
            ]
        ]
        h.api.keyPackagesResponseJSON = try JSONSerialization.data(withJSONObject: kpDict)

        let existingStandardDM: [String: Any] = [
            "channel": [
                "id": h.cid.id,
                "type": h.cid.type.rawValue,
                "cid": h.cid.rawValue,
                "mls_enabled": false,
                "created_at": "2026-12-15T00:00:00Z",
                "updated_at": "2026-12-15T00:00:00Z",
                "members": [],
                "member_count": 2
            ],
            "messages": [],
            "read": []
        ]
        h.api.createChannelResponseJSON = try JSONSerialization.data(withJSONObject: existingStandardDM)

        let payload = ChannelEditDetailPayload(
            type: .messaging,
            name: nil,
            imageURL: nil,
            isPublic: false,
            members: ["user-a", "user-b"]
        )
        let query = ChannelQuery(
            channelPayload: payload,
            projectId: "proj",
            mlsEnabled: true
        )

        let expectedCid = h.repo.hashChannelId(projectId: "proj", userIds: ["user-a", "user-b"])
        let existingStandardDMFixed: [String: Any] = [
            "channel": [
                "id": expectedCid.id,
                "type": expectedCid.type.rawValue,
                "cid": expectedCid.rawValue,
                "mls_enabled": false,
                "created_at": "2026-12-15T00:00:00Z",
                "updated_at": "2026-12-15T00:00:00Z",
                "members": [],
                "member_count": 2
            ],
            "messages": [],
            "read": []
        ]
        h.api.createChannelResponseJSON = try JSONSerialization.data(withJSONObject: existingStandardDMFixed)

        let exp = expectation(description: "createChannel returns existing standard DM")
        var returnedMlsEnabled: Bool?
        var returnedError: Error?
        h.updater.update(channelQuery: query, isInRecoveryMode: false, onChannelCreated: { _ in }) { result in
            switch result {
            case .success(let payload):
                returnedMlsEnabled = payload.channel.mlsEnabled
            case .failure(let error):
                returnedError = error
            }
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5)
        XCTAssertNil(returnedError, "Unexpected error: \(String(describing: returnedError))")
        XCTAssertEqual(returnedMlsEnabled, false)
        let group = try h.client.loadGroup(with: expectedCid.rawValue)
        XCTAssertEqual(group.epoch(), 0, "Must NOT merge local MLS commit when server returned existing mls_enabled=false DM")
    }

    func testShouldSyncOnLiveE2eeUpgradeMatchesDMAndTeamOnly() {
        XCTAssertTrue(E2eRepository.shouldSyncOnLiveE2eeUpgrade(
            mlsEnabled: true,
            deletedAt: nil,
            channelType: .messaging,
            isJoinedMember: true
        ))
        XCTAssertTrue(E2eRepository.shouldSyncOnLiveE2eeUpgrade(
            mlsEnabled: true,
            deletedAt: nil,
            channelType: .team,
            isJoinedMember: true
        ))
        XCTAssertFalse(E2eRepository.shouldSyncOnLiveE2eeUpgrade(
            mlsEnabled: false,
            deletedAt: nil,
            channelType: .messaging,
            isJoinedMember: true
        ))
        XCTAssertFalse(E2eRepository.shouldSyncOnLiveE2eeUpgrade(
            mlsEnabled: true,
            deletedAt: nil,
            channelType: .topic,
            isJoinedMember: true
        ))
        XCTAssertFalse(E2eRepository.shouldSyncOnLiveE2eeUpgrade(
            mlsEnabled: true,
            deletedAt: Date(),
            channelType: .team,
            isJoinedMember: true
        ))
        XCTAssertFalse(E2eRepository.shouldSyncOnLiveE2eeUpgrade(
            mlsEnabled: true,
            deletedAt: nil,
            channelType: .messaging,
            isJoinedMember: false
        ))
    }

    func testTopicChannelDTOInheritsParentTeamMlsEnabledLive() throws {
        let h = try makeHarness { _, _ in }
        defer { try? FileManager.default.removeItem(at: h.root) }

        let parentCid = try ChannelId(cid: "team:proj:team-live-upgrade")
        let nonGatedTopicCid = try ChannelId(cid: "topic:proj:topic-live-upgrade")
        let gatedTopicCid = try ChannelId(cid: "topic:proj:topic-gated-upgrade")
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000).bridgeDate
        let enabledDate = Date(timeIntervalSince1970: 1_700_000_600).bridgeDate

        try h.database.writableContext.performAndWait {
            let context = h.database.writableContext
            let parent = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: context) as! ChannelDTO
            parent.cid = parentCid.rawValue
            parent.typeRawValue = parentCid.type.rawValue
            parent.createdAt = initialDate
            parent.updatedAt = initialDate
            parent.defaultSortingAt = initialDate
            parent.mlsEnabled = false

            let topic = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: context) as! ChannelDTO
            topic.cid = nonGatedTopicCid.rawValue
            topic.typeRawValue = nonGatedTopicCid.type.rawValue
            topic.parentcid = parentCid.rawValue
            topic.parent = parent
            topic.createdAt = initialDate
            topic.updatedAt = initialDate
            topic.defaultSortingAt = initialDate
            topic.mlsEnabled = false

            let gated = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: context) as! ChannelDTO
            gated.cid = gatedTopicCid.rawValue
            gated.typeRawValue = gatedTopicCid.type.rawValue
            gated.parentcid = parentCid.rawValue
            gated.parent = parent
            gated.gate = NSNumber(value: true)
            gated.createdAt = initialDate
            gated.updatedAt = initialDate
            gated.defaultSortingAt = initialDate
            gated.mlsEnabled = false

            try context.save()
        }
        h.database.viewContext.performAndWait {
            h.database.viewContext.refreshAllObjects()
            XCTAssertFalse(ChannelDTO.load(cid: nonGatedTopicCid, context: h.database.viewContext)?.isE2eeEnabled ?? true)
        }

        // Simulate live channel.updated flipping parent team mlsEnabled -> true and notifying child topics.
        try h.database.writableContext.performAndWait {
            let context = h.database.writableContext
            let parent = try XCTUnwrap(ChannelDTO.load(cid: parentCid, context: context))
            parent.mlsEnabled = true
            parent.mlsEnabledAt = enabledDate
            parent.updatedAt = enabledDate
            parent.notifyInheritedTopicsOfParentMlsEnabled(enabledAt: enabledDate)
            try context.save()
        }

        h.database.viewContext.performAndWait {
            h.database.viewContext.refreshAllObjects()
            let topicDTO = ChannelDTO.load(cid: nonGatedTopicCid, context: h.database.viewContext)
            let gatedDTO = ChannelDTO.load(cid: gatedTopicCid, context: h.database.viewContext)
            XCTAssertEqual(topicDTO?.isE2eeEnabled, true, "Non-gated topic must inherit live parent team mlsEnabled")
            XCTAssertEqual(topicDTO?.mlsEnabled, false, "Non-gated topic must keep its own mlsEnabled=false so it does not form a separate MLS group")
            XCTAssertEqual(topicDTO?.mlsEnabledAt, enabledDate, "Non-gated topic must receive parent mlsEnabledAt and trigger CoreData change notification")
            XCTAssertEqual(gatedDTO?.isE2eeEnabled, false, "Gated topic must stay isolated from parent team mlsEnabled")
            XCTAssertNil(gatedDTO?.mlsEnabledAt)
        }
    }

    func testEnableEncryptionPolicy2bAllowsTeamWithPendingAndBannedViaSoloBootstrapAndOmitsEmptyWelcome() throws {
        let h = try makeHarness(cidString: "team:proj:\(UUID().uuidString)") { channel, session in
            self.insertMember(in: session, channel: channel, userId: "user-a", role: .owner, asMembership: true)
            self.insertMember(in: session, channel: channel, userId: "user-pending", role: .pending)
            self.insertMember(in: session, channel: channel, userId: "user-banned", role: .member)
            channel.members.first(where: { $0.user.userId == "user-banned" })?.isBanned = true
        }
        defer { try? FileManager.default.removeItem(at: h.root) }

        // Bellboy Policy 2b /key_packages excludes Pending and Banned -> returns empty members list.
        let payloadDict: [String: Any] = ["members": [], "outcomes": []]
        h.api.keyPackagesResponseJSON = try JSONSerialization.data(withJSONObject: payloadDict)

        let exp = expectation(description: "team Policy 2b solo enable succeeds")
        var receivedError: Error?
        h.updater.enableEncryption(in: h.cid) { error in
            receivedError = error
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertNil(receivedError)
        XCTAssertEqual(h.api.consumeKeyPackagesCount, 1)
        XCTAssertEqual(h.api.enableEncryptionCount, 1)
        let enableBody = try XCTUnwrap(h.api.lastEnableBody)
        XCTAssertEqual(enableBody.epoch, 0)
        XCTAssertTrue(enableBody.welcome.isEmpty)

        // Encoded JSON omits empty welcome for solo epoch 0 -> 1.
        let encoded = try JSONEncoder().encode(enableBody)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(json["welcome"], "Solo epoch 0 -> 1 payload must omit empty welcome key")

        let group = try h.client.loadGroup(with: h.cid.rawValue)
        XCTAssertEqual(group.epoch(), 1)
    }

    func testEnableEncryptionRejectsNonGatedTopicWithoutNetwork() throws {
        let h = try makeHarness(cidString: "topic:proj:\(UUID().uuidString)") { channel, session in
            channel.gate = NSNumber(value: false)
            self.insertMember(in: session, channel: channel, userId: "user-a", role: .owner, asMembership: true)
        }
        defer { try? FileManager.default.removeItem(at: h.root) }

        let exp = expectation(description: "non-gated topic rejected")
        var receivedError: Error?
        h.updater.enableEncryption(in: h.cid) { error in
            receivedError = error
            exp.fulfill()
        }
        wait(for: [exp], timeout: 3)

        XCTAssertNotNil(receivedError)
        XCTAssertEqual(h.api.consumeKeyPackagesCount, 0)
        XCTAssertEqual(h.api.enableEncryptionCount, 0)
    }
}
