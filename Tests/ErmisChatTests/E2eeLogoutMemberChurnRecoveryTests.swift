import CoreData
import CryptoKit
import open_mls_ios
import XCTest
@testable import ErmisChat

final class E2eeLogoutMemberChurnRecoveryTests: XCTestCase {
    private let user = "lcr-ios-user"

    private final class SecureStore: MlsDeviceIdSecureStoring {
        var values: [String: String] = [:]
        func load(userId: String) throws -> String? { values[userId] }
        func save(deviceId: String, userId: String) throws { values[userId] = deviceId }
        func remove(userId: String) throws { values.removeValue(forKey: userId) }
    }

    private final class Peer {
        let provider = Provider()
        let identity: Identity
        let group: Group
        let cid: String

        init(_ cid: String, userId: String = "lcr-peer-owner") throws {
            self.cid = cid
            self.identity = try Identity(provider: provider, userId: userId)
            self.group = try Group.createWithCid(provider: provider, founder: identity, cid: cid)
            try group.saveState(provider: provider)
        }

        func welcome(
            _ client: MlsClient,
            user: String,
            at: String,
            eventId: String = UUID().uuidString.lowercased(),
            keyPackage: KeyPackage? = nil
        ) throws -> ([String: Any], Data, RatchetTree) {
            let target = try keyPackage ?? KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
            let add = try group.addMembers(provider: provider, sender: identity, newMembers: [target])
            try group.mergePendingCommit(provider: provider)
            try group.saveState(provider: provider)
            let welcome = try XCTUnwrap(add.welcome)
            let tree = group.exportRatchetTree()
            let event: [String: Any] = [
                "event_id": eventId,
                "created_at": at,
                "type": "protocol",
                "data": [
                    "type": "welcome",
                    "epoch": group.epoch(),
                    "group_generation": 0,
                    "user": ["id": "lcr-peer-owner", "project_id": "project"],
                    "created_at": at,
                    "target_user_ids": [user],
                    "target_device_ids": [try XCTUnwrap(client.currentDeviceId)],
                    "welcome": welcome.base64EncodedString(),
                    "ratchet_tree": tree.toBytes().base64EncodedString()
                ]
            ]
            return (event, welcome, tree)
        }

        func removeUser(_ userId: String) throws {
            let leaves = group.membersByUserId(userId: userId).map(\.index)
            guard !leaves.isEmpty else { return }
            _ = try group.removeMembers(provider: provider, sender: identity, memberIndices: leaves)
            try group.mergePendingCommit(provider: provider)
            try group.saveState(provider: provider)
        }

        func advanceEpochs(_ count: Int) throws {
            for _ in 0..<count {
                _ = try group.selfUpdate(provider: provider, sender: identity)
                try group.mergePendingCommit(provider: provider)
                try group.saveState(provider: provider)
            }
        }

        func message(_ id: String, at: String, text: String) throws -> [String: Any] {
            let body = try JSONEncoder().encode(E2ePayload(text: text, attachments: [], stickerUrl: nil))
            let cipher = try group.createMessage(provider: provider, sender: identity, plaintext: body)
            try group.saveState(provider: provider)
            let data: [String: Any] = [
                "id": id,
                "cid": cid,
                "type": "regular",
                "content_type": "mls",
                "text": "",
                "created_at": at,
                "updated_at": at,
                "user": ["id": "lcr-peer-owner", "project_id": "project"],
                "mls_ciphertext": cipher.base64EncodedString(),
                "mls_epoch": group.epoch(),
                "group_generation": 0,
                "e2ee_group_id": cid
            ]
            return ["event_id": id, "created_at": at, "type": "application", "data": data]
        }

        func groupInfoPayload(channel: [String: Any], prerequisite: String? = "active_member_recovery") throws -> [String: Any] {
            let info = try group.exportGroupInfo(provider: provider, sender: identity, withRatchetTree: true)
            var result: [String: Any] = [
                "channel": channel,
                "group_info": info.base64EncodedString(),
                "epoch": group.epoch(),
                "hash": SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined(),
                "is_stale": false,
                "group_generation": 0
            ]
            if let prerequisite {
                result["external_join_prerequisite"] = ["reason": prerequisite]
            }
            return result
        }

        func processExternalCommit(_ commitData: Data) throws {
            _ = try group.processMessage(provider: provider, msg: commitData)
            try group.saveState(provider: provider)
        }

        func decryptFromPeer(_ ciphertext: Data) throws -> E2ePayload {
            let processed = try group.processMessage(provider: provider, msg: ciphertext)
            try group.saveState(provider: provider)
            return try JSONDecoder().decode(E2ePayload.self, from: try XCTUnwrap(processed.content))
        }
    }

    private final class FixtureAPI: APIClient {
        let lock = NSLock()
        var roots: [[String: Any]] = []
        var topics: [[String: Any]] = []
        var events: [String: [[String: Any]]] = [:]
        var generationEpochByCid: [String: Int] = [:]
        var groupInfoByCid: [String: [String: Any]] = [:]
        var acceptedMembershipByCid: [String: [String: Any]] = [:]
        var syncHandler: ((E2eSyncRequestBody) throws -> Result<[String: Any], Error>)?
        var onExternalJoinSubmit: ((ChannelId, [String: Any]) throws -> Void)?
        var commitEventIdByCid: [String: String] = [:]

        private(set) var syncRequests: [E2eSyncRequestBody] = []
        private(set) var externalJoinCount = 0
        private(set) var rejectInviteRequests: [ChannelId] = []
        private(set) var acceptInviteRequests: [ChannelId] = []
        private(set) var channelQueryCount = 0
        private var submittedByOperationId: [String: (cid: String, body: [String: Any])] = [:]

        func canonicalEvents(_ rows: [[String: Any]], scope: String) -> [[String: Any]] {
            rows.map { row in
                guard row["type"] as? String == "protocol", var data = row["data"] as? [String: Any] else { return row }
                var result = row
                result["cid"] = scope
                data["event_id"] = row["event_id"]
                data["created_at"] = row["created_at"]
                result["data"] = data
                return result
            }
        }

        func setEvents(_ rows: [[String: Any]], scope: String) {
            let canonical = canonicalEvents(rows, scope: scope)
            lock.lock()
            events[scope] = canonical
            lock.unlock()
        }

        func appendEvents(_ rows: [[String: Any]], scope: String) {
            let canonical = canonicalEvents(rows, scope: scope)
            lock.lock()
            events[scope, default: []].append(contentsOf: canonical)
            lock.unlock()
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
            case .invite(let cid, let type) where type == "accept":
                lock.lock(); acceptInviteRequests.append(cid); lock.unlock()
                reply([:])
            case .invite(let cid, let type) where type == "reject":
                lock.lock(); rejectInviteRequests.append(cid); lock.unlock()
                reply([:])
            case .updateChannel(let apiPath):
                lock.lock()
                channelQueryCount += 1
                let membership = acceptedMembershipByCid[apiPath]
                    ?? acceptedMembershipByCid.first(where: { (try? ChannelId(cid: $0.key).apiPath) == apiPath })?.value
                lock.unlock()
                if let membership {
                    reply(membership)
                } else {
                    completion(.failure(ClientError("Unexpected channel query for \(apiPath)")))
                }
            case .channels:
                guard let query = endpoint.body as? ChannelListQuery,
                      let encoded = try? JSONEncoder.ermis.encode(query),
                      let body = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
                      let filter = body["filter_conditions"] as? [String: Any] else {
                    completion(.failure(ClientError("Invalid fixture channel query")))
                    return
                }
                let isTopics = filter["type"] as? [String] == ["topic"]
                lock.lock()
                let source = isTopics ? topics : roots
                lock.unlock()
                let offset = query.pagination.offset
                reply(["channels": Array(source.dropFirst(offset).prefix(query.pagination.pageSize))])
            case .mlsGeneration(let cid):
                lock.lock()
                let epoch = generationEpochByCid[cid.rawValue] ?? 0
                lock.unlock()
                reply([
                    "group_generation": 0,
                    "current_epoch": epoch,
                    "membership_version": "lcr-fixture",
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
                syncRequests.append(body)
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
                lock.lock()
                for (cid, cursor) in body.cursors {
                    let page = events[cid] ?? []
                    let next: [String: Any] = [
                        "created_at": page.last?["created_at"] ?? cursor.createdAt,
                        "event_id": page.last?["event_id"] ?? cursor.eventId
                    ]
                    channels[cid] = [
                        "events": page,
                        "has_more": false,
                        "next_cursor": page.isEmpty ? NSNull() as Any : next
                    ]
                }
                lock.unlock()
                reply(["channels": channels])
            case .getGroupInfo(let cid):
                lock.lock()
                let info = groupInfoByCid[cid.rawValue]
                lock.unlock()
                if let info {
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
                    let callback = onExternalJoinSubmit
                    lock.unlock()
                    try callback?(cid, object)
                    lock.lock()
                    externalJoinCount += 1
                    submittedByOperationId[opId] = (cid.rawValue, object)
                    lock.unlock()
                    completion(.failure(URLError(.timedOut)))
                } catch {
                    completion(.failure(error))
                }
            case .mlsControl(let path) where path.contains("/external_join/operations/"):
                let operation = String(path.split(separator: "/").last ?? "")
                lock.lock()
                let saved = submittedByOperationId[operation]
                let eventId = saved.flatMap { commitEventIdByCid[$0.cid] } ?? "00000000-0000-4000-8000-000000000099"
                lock.unlock()
                guard let saved else {
                    reply([
                        "version": 1,
                        "operation_id": operation,
                        "cid": "",
                        "state": "outcome_unknown"
                    ])
                    return
                }
                let hash: (String) -> String = { key in
                    let data = (saved.body[key] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
                    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                }
                reply([
                    "version": 1,
                    "operation_id": operation,
                    "cid": saved.cid,
                    "state": "accepted",
                    "group_generation": saved.body["group_generation"] ?? 0,
                    "epoch": saved.body["epoch"] ?? 0,
                    "commit_sha256": hash("commit"),
                    "group_info_sha256": hash("group_info"),
                    "event_id": eventId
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
        let api: FixtureAPI
        let center: EventNotificationCenter
        var client: MlsClient
        var repo: E2eRepository
        var updater: ChannelListUpdater

        mutating func simulateLogoutAndRelogin(userId: String) throws {
            repo.reset()
            let reopened = MlsClient(
                storageFolderURL: root,
                deviceIdStore: devices,
                userDefaults: defaults,
                importLegacyStorage: false
            )
            try reopened.setup(with: userId)
            let newRepo = E2eRepository(
                database: db,
                eventNotificationCenter: center,
                mlsClient: reopened,
                apiClient: api
            )
            let newUpdater = ChannelListUpdater(
                database: db,
                apiClient: api,
                e2eRepository: newRepo
            )
            client = reopened
            repo = newRepo
            updater = newUpdater
        }

        func cleanup() {
            repo.reset()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func channelRow(
        _ id: String,
        role: String? = "member",
        userId: String? = nil,
        createdAt: String = "2026-11-19T00:00:00Z",
        memberCreatedAt: String = "2026-11-19T00:00:00Z",
        mlsEpoch: Int = 0
    ) -> [String: Any] {
        let effectiveUser = userId ?? user
        let channel: [String: Any] = [
            "cid": id,
            "type": "team",
            "created_at": createdAt,
            "updated_at": createdAt,
            "mls_enabled": true,
            "mls_epoch": mlsEpoch
        ]
        var result: [String: Any] = [
            "channel": channel,
            "messages": [],
            "read": [],
            "topics": []
        ]
        if let role {
            result["membership"] = [
                "user_id": effectiveUser,
                "user": ["id": effectiveUser, "project_id": "project"],
                "channel_role": role,
                "blocked": false,
                "banned": false,
                "created_at": memberCreatedAt
            ]
        }
        return result
    }

    private func makeFixture(
        userId: String? = nil,
        prepare: ((MlsClient) throws -> Void)? = nil
    ) throws -> SessionFixture {
        let effectiveUser = userId ?? user
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lcr-ios-\(UUID().uuidString)")
        let suite = "lcr-ios-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let devices = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: SecureStore())
        let client = MlsClient(
            storageFolderURL: root,
            deviceIdStore: devices,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try client.setup(with: effectiveUser)
        try prepare?(client)

        let db = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !db.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let now = Date()
        let currentUser = CurrentUserPayload(
            id: effectiveUser,
            projectId: "project",
            name: "LCR Fixture User",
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
            try session.saveCurrentUser(payload: currentUser, projectId: "project")
        }

        let base = try XCTUnwrap(URL(string: "https://lcr-fixture.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = FixtureAPI(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        let center = EventNotificationCenter(database: db)
        center.add(middlewares: [
            EventDataProcessorMiddleware(),
            TypingStartCleanupMiddleware(emitEvent: { [weak center] in center?.process($0) }),
            ChannelReadUpdaterMiddleware(newProcessedMessageIds: { [weak center] in center?.newMessageIds ?? [] }),
            UserTypingStateUpdaterMiddleware(),
            ChannelTopicEventMiddleware(),
            ChannelTruncatedEventMiddleware(),
            MemberEventMiddleware(),
            UserChannelBanEventsMiddleware(),
            UserWatchingEventMiddleware(),
            UserUpdateMiddleware(),
            ChannelVisibilityEventMiddleware(),
            EventDTOConverterMiddleware()
        ])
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

    private func listQuery(userId: String? = nil) -> ChannelListQuery {
        var q = ChannelListQuery(filter: .allChannels(memberId: userId ?? user, projectId: "project"), pageSize: 10)
        q.shouldLoadAllChannels = true
        q.sessionReadinessProjectId = "project"
        return q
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

    private func decodeChannelPayload(_ row: [String: Any]) throws -> ChannelPayload {
        let data = try JSONSerialization.data(withJSONObject: ["channels": [row]])
        return try XCTUnwrap(JSONDecoder.default.decode(ChannelListPayload.self, from: data).channels.first)
    }

    private func injectRealtimeProtocol(_ envelope: [String: Any], cid: String, into f: SessionFixture) throws {
        let wire: [String: Any] = [
            "type": "protocol",
            "cid": cid,
            "event_id": try XCTUnwrap(envelope["event_id"]),
            "created_at": try XCTUnwrap(envelope["created_at"]),
            "protocol_data": try XCTUnwrap(envelope["data"])
        ]
        let payload = try JSONDecoder.default.decode(
            EventPayload.self,
            from: JSONSerialization.data(withJSONObject: wire)
        )
        var event = try MLSEvent(
            cid: ChannelId(cid: cid),
            parentCid: nil,
            topicCids: [],
            user: nil,
            mlsProtocol: XCTUnwrap(payload.mlsProtocol),
            createdAt: XCTUnwrap(payload.createdAt)
        )
        event.protocolEnvelope = try XCTUnwrap(payload.mlsSyncEnvelope)
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: event)
    }

    private func assertOutgoingSendAndDecrypt(
        repo: E2eRepository,
        peer: Peer,
        cid: ChannelId,
        senderUserId: String,
        text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let msgId = UUID().uuidString.lowercased()
        let request = MessageRequestBody(
            id: msgId,
            user: UserRequestBody(id: senderUserId, name: nil, imageURL: nil),
            text: text
        )
        let payload = E2ePayload(text: text, attachments: [], stickerUrl: nil)
        let intent = try repo.prepareOutgoingSend(request, payload: payload, cid: cid)
        let ciphertext = try XCTUnwrap(intent.ciphertext, file: file, line: line)
        let decrypted = try peer.decryptFromPeer(ciphertext)
        XCTAssertEqual(decrypted.text, text, file: file, line: line)
    }

    // MARK: - T1 (I-RC1): Logout -> Remove/Re-Add Churn -> Re-Login (retiredGroups -> External Join)

    func testT1a_LogoutRemoveReaddNoWelcomeResetsRetiredCursorsSkipsStalePageAndRecoversViaExternalJoin() throws {
        let cidString = "team:project:lcr-t1a-retired"
        let cid = try ChannelId(cid: cidString)
        let peer = try Peer(cidString)
        let fmt = ISO8601DateFormatter()
        let t0 = "2026-11-19T10:00:00Z" // Initial join before logout
        let tStale = "2026-11-19T10:00:30Z" // Stale pre-removal message while logged out
        let tRemoved = "2026-11-19T10:01:00Z" // Kicked while logged out
        let tReadded = "2026-11-19T10:02:00Z" // Re-invited & accepted while logged out (no usable Welcome)
        let tJoinCommit = "2026-11-19T10:03:00Z"
        let tPostMsg = "2026-11-19T10:03:05Z"

        // Pre-logout: user joined group at epoch 1 and persisted pre-removal durable cursors at t0.
        var f = try makeFixture(prepare: { client in
            let (_, initialWelcome, initialTree) = try peer.welcome(client, user: self.user, at: t0)
            _ = try client.joinWithWelcome(cid: cidString, welcome: initialWelcome, ratchetTree: initialTree, expectedEpoch: 1)
        })
        defer { f.cleanup() }
        let initialRow = channelRow(cidString, role: "member", memberCreatedAt: t0, mlsEpoch: 1)
        let initialPayload = try decodeChannelPayload(initialRow)
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: initialPayload, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = fmt.date(from: t0)?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let inbox = E2eeDurableInboxStore(database: f.db)
        let preLogoutCursor = ScopeSyncCursorPayload(createdAt: t0, eventId: "00000000-0000-4000-8000-000000000001")
        let preLogoutEventJSON = """
        {"event_id":"00000000-0000-4000-8000-000000000001","created_at":"\(t0)","type":"invite_messaging_skipped","data":{"mls_enabled":true,"member":{"user_id":"other","user":{"id":"other","project_id":"project"},"channel_role":"skipped"}}}
        """
        let preLogoutEnvelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: Data(preLogoutEventJSON.utf8))
        _ = try inbox.persistPage(accountId: user, scopeCid: cidString, events: [preLogoutEnvelope], hasMore: false, nextCursor: preLogoutCursor)
        try inbox.markApplied(accountId: user, scopeCid: cidString, envelope: preLogoutEnvelope)

        // While logged out: stale pre-removal message, then peer kicks user and advances group.
        let staleMsgId = "00000000-0000-4000-8000-000000000011"
        let stalePreRemovalMsg = try peer.message(staleMsgId, at: tStale, text: "stale pre-removal")
        try peer.removeUser(user)
        try peer.advanceEpochs(3)

        // Logout -> Re-login retaining user-scoped Core Data & OpenMLS DB.
        try f.simulateLogoutAndRelogin(userId: user)

        let postChurnRow = channelRow(cidString, role: "member", memberCreatedAt: tReadded, mlsEpoch: Int(peer.group.epoch()))
        f.api.roots = [postChurnRow]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(postChurnRow["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )
        let extCommitEventId = "00000000-0000-4000-8000-000000000044"
        let postJoinMsgId = "00000000-0000-4000-8000-000000000045"
        let postJoinText = "post-recovery-t1a-hello"
        f.api.commitEventIdByCid[cidString] = extCommitEventId

        var postExternalJoinEvents: [[String: Any]] = []
        f.api.onExternalJoinSubmit = { [weak client = f.client] _, body in
            let commitBase64 = try XCTUnwrap(body["commit"] as? String)
            let commitData = try XCTUnwrap(Data(base64Encoded: commitBase64))
            try peer.processExternalCommit(commitData)
            let commitEvent: [String: Any] = [
                "event_id": extCommitEventId,
                "created_at": tJoinCommit,
                "type": "protocol",
                "data": [
                    "type": "external_commit",
                    "epoch": body["epoch"] ?? peer.group.epoch(),
                    "created_at": tJoinCommit,
                    "group_generation": 0,
                    "commit": commitBase64,
                    "device_id": try XCTUnwrap(client?.currentDeviceId),
                    "user": ["id": self.user, "project_id": "project"]
                ]
            ]
            let newMessage = try peer.message(postJoinMsgId, at: tPostMsg, text: postJoinText)
            postExternalJoinEvents = f.api.canonicalEvents([commitEvent, newMessage], scope: cidString)
        }

        let removalEventId = "00000000-0000-4000-8000-000000000022"
        let removedBoundary = ScopeSyncCursorPayload(createdAt: tRemoved, eventId: "00000000-0000-0000-0000-000000000000")
        var observedCursors: [ScopeSyncCursorPayload] = []

        f.api.syncHandler = { body in
            if let c = body.cursors[cidString] {
                observedCursors.append(c)
            }
            if body.removedCursor?.eventId != removalEventId {
                // First response: pre-removal stale events alongside removed_channels tombstone.
                return .success([
                    "channels": [
                        cidString: [
                            "events": [stalePreRemovalMsg],
                            "has_more": false,
                            "next_cursor": ["created_at": tStale, "event_id": staleMsgId]
                        ]
                    ],
                    "removed_channels": [
                        "events": [[
                            "event_id": removalEventId,
                            "cid": cidString,
                            "removed_at": tRemoved,
                            "removal_type": "kicked",
                            "self_remove": false
                        ]],
                        "has_more": false,
                        "next_cursor": ["event_id": removalEventId, "removed_at": tRemoved]
                    ]
                ])
            }
            // Post-removal sync: empty before external join, then external_commit + post-join message.
            let page = postExternalJoinEvents
            let next: Any = page.isEmpty ? NSNull() : [
                "created_at": page.last?["created_at"] ?? tRemoved,
                "event_id": page.last?["event_id"] ?? removalEventId
            ]
            return .success([
                "channels": [
                    cidString: [
                        "events": page,
                        "has_more": false,
                        "next_cursor": next
                    ]
                ]
            ])
        }

        f.updater.update(channelListQuery: listQuery(), userId: user)
        awaitCondition {
            f.repo.readiness(for: cid) == .ready && !f.repo.sessionProgress.hasPendingWork
        }

        XCTAssertEqual(f.repo.readiness(for: cid), .ready, "Retired group without Welcome must recover to .ready, never .failed (group_missing)")
        XCTAssertEqual(f.api.externalJoinCount, 1)
        XCTAssertTrue(observedCursors.contains(removedBoundary), "Re-fetch after retireOldGroup must start cleanly from removal boundary")
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), peer.group.epoch())

        // Stale pre-removal event must NOT have been applied/decrypted.
        var staleDecrypted: String?
        var postJoinDecrypted: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            staleDecrypted = MessageDecryptDTO.load(messageId: staleMsgId, context: f.db.backgroundReadOnlyContext)?.text
            postJoinDecrypted = MessageDecryptDTO.load(messageId: postJoinMsgId, context: f.db.backgroundReadOnlyContext)?.text
        }
        XCTAssertNil(staleDecrypted, "Stale pre-removal events from the first response must not be applied")
        XCTAssertEqual(postJoinDecrypted, postJoinText, "New post-recovery message must decrypt cleanly")

        // Outgoing send immediately after recovery must succeed and decrypt on peer.
        try assertOutgoingSendAndDecrypt(
            repo: f.repo,
            peer: peer,
            cid: cid,
            senderUserId: user,
            text: "ios-post-t1a-send"
        )
    }

    func testT1b_LogoutRemoveReaddNoMatchingKeyPackageWelcomeRecoversInMultiChannelBatch() throws {
        let healthyCidString = "team:project:lcr-t1b-healthy"
        let retiredCidString = "team:project:lcr-t1b-retired"
        let healthyCid = try ChannelId(cid: healthyCidString)
        let retiredCid = try ChannelId(cid: retiredCidString)
        let peer = try Peer(retiredCidString)
        let fmt = ISO8601DateFormatter()
        let t0 = "2026-11-19T11:00:00Z"
        let tRemoved = "2026-11-19T11:01:00Z"
        let tWelcome = "2026-11-19T11:02:00Z"
        let tJoinCommit = "2026-11-19T11:03:00Z"

        var f = try makeFixture(prepare: { client in
            // Healthy group installed locally.
            let healthyGroup = try Group.createWithCid(
                provider: XCTUnwrap(client.provider),
                founder: XCTUnwrap(client.identity),
                cid: healthyCidString
            )
            try healthyGroup.saveState(provider: XCTUnwrap(client.provider))

            // Retired group installed at epoch 1 before logout.
            let (_, initialWelcome, initialTree) = try peer.welcome(client, user: self.user, at: t0)
            _ = try client.joinWithWelcome(cid: retiredCidString, welcome: initialWelcome, ratchetTree: initialTree, expectedEpoch: 1)
        })
        defer { f.cleanup() }
        let oldRetiredPayload = try decodeChannelPayload(channelRow(retiredCidString, role: "member", memberCreatedAt: t0, mlsEpoch: 1))
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: oldRetiredPayload, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = fmt.date(from: t0)?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }

        // While logged out: kick user, then re-add with a KeyPackage from another device (so this device gets NoMatchingKeyPackage).
        try peer.removeUser(user)
        let otherDeviceProvider = Provider()
        let otherDeviceIdentity = try Identity(provider: otherDeviceProvider, userId: user)
        let foreignKP = try otherDeviceIdentity.keyPackage(provider: otherDeviceProvider)
        let foreignWelcomeEventId = "00000000-0000-4000-8000-000000000051"
        let (foreignWelcome, _, _) = try peer.welcome(
            f.client,
            user: user,
            at: tWelcome,
            eventId: foreignWelcomeEventId,
            keyPackage: foreignKP
        )

        try f.simulateLogoutAndRelogin(userId: user)

        let healthyRow = channelRow(healthyCidString, role: "member", memberCreatedAt: t0, mlsEpoch: 0)
        let retiredRow = channelRow(retiredCidString, role: "member", memberCreatedAt: tWelcome, mlsEpoch: Int(peer.group.epoch()))
        f.api.roots = [healthyRow, retiredRow]
        f.api.generationEpochByCid[retiredCidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[retiredCidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(retiredRow["channel"] as? [String: Any]),
            prerequisite: nil // NoMatchingKeyPackage typed prerequisite authorizes external join even without active_member_recovery
        )
        let extCommitEventId = "00000000-0000-4000-8000-000000000052"
        f.api.commitEventIdByCid[retiredCidString] = extCommitEventId
        var extCommitEvents: [[String: Any]] = []
        f.api.onExternalJoinSubmit = { [weak client = f.client] _, body in
            let commitBase64 = try XCTUnwrap(body["commit"] as? String)
            try peer.processExternalCommit(XCTUnwrap(Data(base64Encoded: commitBase64)))
            let commitEvent: [String: Any] = [
                "event_id": extCommitEventId,
                "created_at": tJoinCommit,
                "type": "protocol",
                "data": [
                    "type": "external_commit",
                    "epoch": body["epoch"] ?? peer.group.epoch(),
                    "created_at": tJoinCommit,
                    "group_generation": 0,
                    "commit": commitBase64,
                    "device_id": try XCTUnwrap(client?.currentDeviceId),
                    "user": ["id": self.user, "project_id": "project"]
                ]
            ]
            extCommitEvents = f.api.canonicalEvents([commitEvent], scope: retiredCidString)
        }

        let removalEventId = "00000000-0000-4000-8000-000000000050"
        var deliveredForeignWelcome = false
        f.api.syncHandler = { body in
            var channels: [String: Any] = [:]
            if body.cursors[healthyCidString] != nil {
                channels[healthyCidString] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
            }
            if body.removedCursor?.eventId != removalEventId {
                if body.cursors[retiredCidString] != nil {
                    channels[retiredCidString] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                }
                return .success([
                    "channels": channels,
                    "removed_channels": [
                        "events": [[
                            "event_id": removalEventId,
                            "cid": retiredCidString,
                            "removed_at": tRemoved,
                            "removal_type": "kicked",
                            "self_remove": false
                        ]],
                        "has_more": false,
                        "next_cursor": ["event_id": removalEventId, "removed_at": tRemoved]
                    ]
                ])
            }
            if body.cursors[retiredCidString] != nil {
                if !deliveredForeignWelcome {
                    deliveredForeignWelcome = true
                    let canonical = f.api.canonicalEvents([foreignWelcome], scope: retiredCidString)
                    channels[retiredCidString] = [
                        "events": canonical,
                        "has_more": false,
                        "next_cursor": ["created_at": tWelcome, "event_id": foreignWelcomeEventId]
                    ]
                } else {
                    let next: Any = extCommitEvents.isEmpty ? NSNull() : [
                        "created_at": tJoinCommit,
                        "event_id": extCommitEventId
                    ]
                    channels[retiredCidString] = [
                        "events": extCommitEvents,
                        "has_more": false,
                        "next_cursor": next
                    ]
                }
            }
            return .success(["channels": channels])
        }

        f.updater.update(channelListQuery: listQuery(), userId: user)
        awaitCondition {
            f.repo.readiness(for: healthyCid) == .ready
                && f.repo.readiness(for: retiredCid) == .ready
                && !f.repo.sessionProgress.hasPendingWork
        }

        XCTAssertEqual(f.repo.readiness(for: healthyCid), .ready)
        XCTAssertEqual(f.repo.readiness(for: retiredCid), .ready)
        XCTAssertEqual(f.api.externalJoinCount, 1)
        try assertOutgoingSendAndDecrypt(
            repo: f.repo,
            peer: peer,
            cid: retiredCid,
            senderUserId: user,
            text: "ios-post-t1b-send"
        )
    }

    // MARK: - T2 (I-RC2): Logout -> Retained Group Lagging +20 Epochs with history_gap

    func testT2a_LogoutRetainedGroupLagging20EpochsHistoryGapReplacesViaExternalJoinAndSendsDecrypts() throws {
        let cidString = "team:project:lcr-t2a-lagging"
        let cid = try ChannelId(cid: cidString)
        let peer = try Peer(cidString)
        let fmt = ISO8601DateFormatter()
        let t0 = "2026-11-19T12:00:00Z"
        let tJoinCommit = "2026-11-19T12:30:00Z"
        let tPostMsg = "2026-11-19T12:30:05Z"

        // Pre-logout: user joins at epoch 1 and has a saved pre-logout cursor & old firstDecryptableCursorEventId.
        var f = try makeFixture(prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: t0)
            _ = try client.joinWithWelcome(cid: cidString, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        defer { f.cleanup() }
        let oldCursorId = "00000000-0000-4000-8000-000000000060"
        let initialRow = channelRow(cidString, role: "member", memberCreatedAt: t0, mlsEpoch: 1)
        let initialPayload = try decodeChannelPayload(initialRow)
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: initialPayload, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = fmt.date(from: t0)?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
            dto.mlsFirstDecryptableCursorCreatedAt = fmt.date(from: t0)?.bridgeDate
            dto.mlsFirstDecryptableCursorEventId = oldCursorId
        }
        let inbox = E2eeDurableInboxStore(database: f.db)
        let oldEventJSON = """
        {"event_id":"\(oldCursorId)","created_at":"\(t0)","type":"invite_messaging_skipped","data":{"mls_enabled":true,"member":{"user_id":"other","user":{"id":"other","project_id":"project"},"channel_role":"skipped"}}}
        """
        let oldEnvelope = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: Data(oldEventJSON.utf8))
        let savedCursor = ScopeSyncCursorPayload(createdAt: t0, eventId: oldCursorId)
        _ = try inbox.persistPage(accountId: user, scopeCid: cidString, events: [oldEnvelope], hasMore: false, nextCursor: savedCursor)
        try inbox.markApplied(accountId: user, scopeCid: cidString, envelope: oldEnvelope)

        // While logged out: group jumps +20 epochs (epoch 1 -> epoch 21), and commits are unavailable (history_gap).
        try peer.advanceEpochs(20)
        XCTAssertEqual(peer.group.epoch(), 21)

        // Logout -> Re-login retaining local DB + stale epoch-1 MLS group.
        try f.simulateLogoutAndRelogin(userId: user)

        let reLoginRow = channelRow(cidString, role: "member", memberCreatedAt: t0, mlsEpoch: 21)
        f.api.roots = [reLoginRow]
        f.api.generationEpochByCid[cidString] = 21
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(reLoginRow["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )
        let extCommitEventId = "00000000-0000-4000-8000-000000000061"
        let postMsgId = "00000000-0000-4000-8000-000000000062"
        let postMsgText = "post-history-gap-recovery-epoch-22"
        f.api.commitEventIdByCid[cidString] = extCommitEventId

        var postExternalJoinEvents: [[String: Any]] = []
        f.api.onExternalJoinSubmit = { [weak client = f.client] _, body in
            let commitBase64 = try XCTUnwrap(body["commit"] as? String)
            try peer.processExternalCommit(XCTUnwrap(Data(base64Encoded: commitBase64)))
            let commitEvent: [String: Any] = [
                "event_id": extCommitEventId,
                "created_at": tJoinCommit,
                "type": "protocol",
                "data": [
                    "type": "external_commit",
                    "epoch": body["epoch"] ?? peer.group.epoch(),
                    "created_at": tJoinCommit,
                    "group_generation": 0,
                    "commit": commitBase64,
                    "device_id": try XCTUnwrap(client?.currentDeviceId),
                    "user": ["id": self.user, "project_id": "project"]
                ]
            ]
            let msg = try peer.message(postMsgId, at: tPostMsg, text: postMsgText)
            postExternalJoinEvents = f.api.canonicalEvents([commitEvent, msg], scope: cidString)
        }

        let epochZeroCursor = ScopeSyncCursorPayload(createdAt: "1970-01-01T00:00:00.000000Z", eventId: "00000000-0000-0000-0000-000000000000")
        var sawEpochZeroFallback = false
        f.api.syncHandler = { body in
            if body.cursors[cidString] == epochZeroCursor {
                sawEpochZeroFallback = true
            }
            let page = postExternalJoinEvents
            let next: Any = page.isEmpty ? NSNull() : [
                "created_at": page.last?["created_at"] ?? tJoinCommit,
                "event_id": page.last?["event_id"] ?? postMsgId
            ]
            return .success([
                "channels": [
                    cidString: [
                        "events": page,
                        "has_more": false,
                        "next_cursor": next
                    ]
                ]
            ])
        }

        f.updater.update(channelListQuery: listQuery(), userId: user)
        awaitCondition {
            f.repo.readiness(for: cid) == .ready && !f.repo.sessionProgress.hasPendingWork
        }

        XCTAssertTrue(sawEpochZeroFallback, "Replay must attempt epochZeroCursor fallback before replacing retained group")
        XCTAssertEqual(f.api.externalJoinCount, 1, "Exhausted history_gap must trigger activeMemberRecovery external join with replaceRetainedGroup")
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), 22)
        XCTAssertEqual(peer.group.epoch(), 22)

        // Verify stale firstDecryptableCursorEventId was replaced cleanly by the new external join boundary.
        var newBoundaryId: String?
        var newFirstEpoch: Int64?
        var decryptedText: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            let channel = ChannelDTO.load(cid: cid, context: f.db.backgroundReadOnlyContext)
            newBoundaryId = channel?.mlsFirstDecryptableCursorEventId
            newFirstEpoch = channel?.mlsFirstDecryptableEpoch?.int64Value
            decryptedText = MessageDecryptDTO.load(messageId: postMsgId, context: f.db.backgroundReadOnlyContext)?.text
        }
        XCTAssertEqual(newBoundaryId, extCommitEventId)
        XCTAssertEqual(newFirstEpoch, 22)
        XCTAssertEqual(decryptedText, postMsgText)

        // Outgoing send immediately after retained-group replacement must succeed and decrypt on peer.
        try assertOutgoingSendAndDecrypt(
            repo: f.repo,
            peer: peer,
            cid: cid,
            senderUserId: user,
            text: "ios-post-t2a-send"
        )
    }

    func testT2b_TransientNetworkFailureDuringRetainedReplayDoesNotReplaceRetainedGroup() throws {
        let cidString = "team:project:lcr-t2b-transient"
        let peer = try Peer(cidString)
        let t0 = "2026-11-19T13:00:00Z"

        let f = try makeFixture(prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: t0)
            _ = try client.joinWithWelcome(cid: cidString, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        defer { f.cleanup() }
        try peer.advanceEpochs(5)

        let row = channelRow(cidString, role: "member", memberCreatedAt: t0, mlsEpoch: Int(peer.group.epoch()))
        f.api.roots = [row]
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.groupInfoByCid[cidString] = try peer.groupInfoPayload(
            channel: XCTUnwrap(row["channel"] as? [String: Any]),
            prerequisite: "active_member_recovery"
        )

        var syncCalls = 0
        f.api.syncHandler = { _ in
            syncCalls += 1
            if syncCalls == 1 {
                // Initial bootstrap batch sync succeeds with empty delta so retained recovery runs.
                return .success([
                    "channels": [
                        cidString: ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                    ]
                ])
            }
            // Retained replay sync fails transiently with network timeout.
            return .failure(URLError(.timedOut))
        }

        f.updater.update(channelListQuery: listQuery(), userId: user)
        awaitCondition {
            syncCalls >= 2 && !f.repo.sessionProgress.hasPendingWork
        }

        XCTAssertEqual(f.api.externalJoinCount, 0, "Transient network error during replay must not trigger external join replacement")
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), 1)
    }

    // MARK: - T3 (I-RC3): 16x Reject -> Re-Invite Storm (Invitee & Owner/Evictor)

    func testT3a_InviteeSixteenRejectReinviteStormZeroEarlyGroupZeroKpBurnZeroSpuriousQueriesThenTextbookAccept() throws {
        var pregeneratedKeyPackages: [KeyPackage] = []
        let f = try makeFixture(prepare: { client in
            for _ in 0..<17 {
                pregeneratedKeyPackages.append(try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage())))
            }
        })
        defer { f.cleanup() }

        let cidString = "team:project:lcr-t3a-reject-storm"
        let cid = try ChannelId(cid: cidString)
        let peer = try Peer(cidString)
        let inbox = E2eeDurableInboxStore(database: f.db)
        let fmt = ISO8601DateFormatter()
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let channelUpdater = ChannelUpdater(
            channelRepository: .init(database: f.db, apiClient: f.api),
            callRepository: .init(apiClient: f.api),
            e2eRepository: f.repo,
            paginationStateHandler: MessagesPaginationStateHandler(),
            database: f.db,
            apiClient: f.api
        )

        // Build a real ErmisClient + ChannelController pointing at the same FixtureAPI / DB semantics
        // to verify ChannelController.canBeRecovered becomes false immediately on self-reject (0 HTTP 400s).
        var config = ErmisClientConfig(
            apiKeyString: "fixture-key",
            endpointEnviroment: .init(baseURL: URL(string: "https://lcr-fixture.invalid")!),
            isErmis: false
        )
        config.localStorageScope = .inMemory
        config.localStorageNamespace = "lcr-t3a-cc-\(UUID().uuidString)"
        config.isClientInActiveMode = false
        var env = ErmisClient.Environment()
        env.backgroundTaskSchedulerBuilder = { nil }
        env.webSocketClientBuilder = nil
        let sdkClient = ErmisClient(
            config: config,
            clientId: "fixture",
            projectId: "project",
            rootProjectId: "project",
            chainId: 1,
            environment: env,
            notificationTokenProvider: DefaultNotificationTokenProvider(),
            factory: ErmisClientFactory(config: config, environment: env)
        )
        awaitCondition { !sdkClient.databaseContainer.persistentStoreCoordinator.persistentStores.isEmpty }
        sdkClient.authenticationRepository.setToken(
            token: Token(
                rawValue: "fixture",
                userId: user,
                clientId: "fixture",
                projectId: "project",
                chainId: 1,
                isErmis: false,
                expiration: nil
            ),
            completeTokenWaiters: true
        )

        let channelController = ChannelController(
            channelQuery: .init(cid: cid),
            channelListQuery: nil,
            client: sdkClient,
            environment: .init(channelUpdaterBuilder: { _, _, _, _, _, _ in channelUpdater }),
            isChannelAlreadyCreated: true
        )

        // Reserve one KeyPackage upfront — verify it is NEVER consumed during 16 pending rejects,
        // and we can still join with a textbook Welcome on cycle 17!
        for cycle in 1...16 {
            let inviteAt = fmt.string(from: baseDate.addingTimeInterval(Double(cycle * 10)))
            let rejectAtDate = baseDate.addingTimeInterval(Double(cycle * 10 + 5))

            // 1. Owner invites invitee (pending) and produces a Welcome.
            let pendingRow = channelRow(cidString, role: "pending", memberCreatedAt: inviteAt, mlsEpoch: Int(peer.group.epoch()))
            let pendingPayload = try decodeChannelPayload(pendingRow)
            try f.db.writeAndWait { session in
                _ = try session.saveChannel(payload: pendingPayload, query: nil, cache: nil)
            }

            let welcomeEventId = String(format: "00000000-0000-4000-8000-%012d", cycle)
            let (welcomeEvent, _, _) = try peer.welcome(
                f.client,
                user: user,
                at: inviteAt,
                eventId: welcomeEventId,
                keyPackage: pregeneratedKeyPackages[cycle - 1]
            )

            if cycle % 2 == 0 {
                // Realtime WebSocket Welcome while pending -> must defer durably without joining.
                try injectRealtimeProtocol(welcomeEvent, cid: cidString, into: f)
                awaitCondition {
                    (try? inbox.unappliedWelcomeEventIds(accountId: self.user, scopeCid: cidString).contains(welcomeEventId)) == true
                }
            } else {
                // Ordered scope_sync Welcome while pending -> must defer durably without joining.
                let canonical = f.api.canonicalEvents([welcomeEvent], scope: cidString)
                let decoded = try JSONDecoder.default.decode(
                    E2eSyncEventEnvelope.self,
                    from: JSONSerialization.data(withJSONObject: canonical[0])
                )
                _ = try inbox.persistPage(accountId: user, scopeCid: cidString, events: [decoded], hasMore: false, nextCursor: nil)
                f.repo.scheduleDurableDrain(cid: cid, cidString: cidString, resetProtocolBlock: true)
                awaitCondition {
                    (try? inbox.unappliedWelcomeEventIds(accountId: self.user, scopeCid: cidString).contains(welcomeEventId)) == true
                }
            }

            // WELC-ADM-* invariant while pending: 0 early MLS group, 0 external joins!
            XCTAssertFalse(f.client.isGroupLoaded(cid: cidString), "Cycle \(cycle): pending invitee must never install MLS group before Accept")
            XCTAssertEqual(f.api.externalJoinCount, 0)

            // 2. Invitee rejects invite while ChannelController had previously been recovered/active.
            channelController.state = .remoteDataFetched
            XCTAssertTrue(channelController.canBeRecovered)

            let rejected = expectation(description: "Cycle \(cycle) rejectInvite completes")
            channelController.rejectInvite { error in
                XCTAssertNil(error)
                rejected.fulfill()
            }
            wait(for: [rejected], timeout: 5)

            // Verify immediate self-reject cleanup: ChannelController is no longer recoverable (0 spurious HTTP 400s on reconnect!)
            XCTAssertFalse(channelController.canBeRecovered, "Cycle \(cycle): rejected ChannelController must not remain recoverable")

            // Verify ChannelDTO was evicted from Core Data and unapplied Welcome was discarded.
            awaitCondition {
                var channelGone = false
                f.db.backgroundReadOnlyContext.performAndWait {
                    channelGone = ChannelDTO.load(cid: cid, context: f.db.backgroundReadOnlyContext) == nil
                }
                let welcomesEmpty = (try? inbox.unappliedWelcomeEventIds(accountId: self.user, scopeCid: cidString).isEmpty) == true
                return channelGone && welcomesEmpty
            }

            // Deliver WS notification.invite_rejected AFTER ChannelDTO eviction -> must emit cache-independent signal without error.
            let wsRejectJSON: [String: Any] = [
                "type": "notification.invite_rejected",
                "cid": cidString,
                "mls_enabled": true,
                "created_at": fmt.string(from: rejectAtDate),
                "user": [
                    "id": user,
                    "project_id": "project",
                    "name": "Invitee",
                    "role": "user",
                    "created_at": inviteAt,
                    "updated_at": inviteAt
                ],
                "member": [
                    "user_id": user,
                    "user": [
                        "id": user,
                        "project_id": "project",
                        "name": "Invitee",
                        "role": "user",
                        "created_at": inviteAt,
                        "updated_at": inviteAt
                    ],
                    "channel_role": "rejected",
                    "created_at": inviteAt
                ]
            ]
            let wsEvent = try EventDecoder().decode(from: JSONSerialization.data(withJSONObject: wsRejectJSON))
            let wsDone = expectation(description: "Cycle \(cycle) WS reject signal processed")
            f.center.process(wsEvent) { wsDone.fulfill() }
            wait(for: [wsDone], timeout: 5)

            // Reconnect pulse must NOT trigger any channel query on the rejected ChannelController!
            channelController.eventsController(
                EventsController(notificationCenter: f.center),
                didReceiveEvent: ConnectionStatusUpdated(webSocketConnectionState: .disconnected(source: .serverInitiated(error: nil)))
            )
            channelController.eventsController(
                EventsController(notificationCenter: f.center),
                didReceiveEvent: ConnectionStatusUpdated(webSocketConnectionState: .connected(connectionId: "reconnect-\(cycle)"))
            )

            // Owner removes rejected ghost leaf before next cycle.
            try peer.removeUser(user)
            XCTAssertFalse(f.client.isGroupLoaded(cid: cidString))
        }

        XCTAssertEqual(f.api.rejectInviteRequests.count, 16)
        XCTAssertEqual(f.api.channelQueryCount, 0, "Zero spurious POST /channels/... queries allowed across 16 rejects + reconnects")
        XCTAssertEqual(f.api.externalJoinCount, 0)

        // Cycle 17: Final Re-Invite -> Textbook Welcome -> Accept -> .ready with external_join_delta == 0!
        let finalInviteAt = fmt.string(from: baseDate.addingTimeInterval(200))
        let finalMsgAt = fmt.string(from: baseDate.addingTimeInterval(205))
        let finalPendingRow = channelRow(cidString, role: "pending", memberCreatedAt: finalInviteAt, mlsEpoch: Int(peer.group.epoch()))
        let finalPendingPayload = try decodeChannelPayload(finalPendingRow)
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: finalPendingPayload, query: nil, cache: nil)
        }

        // Reuse Cycle 1's KeyPackage (which was targeted by a rejected pending Welcome!) to
        // cryptographically prove 0 KeyPackage burn occurred during the 16 pending rejects.
        let finalWelcomeId = "00000000-0000-4000-8000-000000000170"
        let (finalWelcome, _, _) = try peer.welcome(
            f.client,
            user: user,
            at: finalInviteAt,
            eventId: finalWelcomeId,
            keyPackage: pregeneratedKeyPackages[0]
        )
        let finalMsgId = "00000000-0000-4000-8000-000000000171"
        let finalMsgText = "cycle-17-textbook-welcome-message"
        let finalMsg = try peer.message(finalMsgId, at: finalMsgAt, text: finalMsgText)

        // Deliver Welcome while still pending -> still 0 early group!
        try injectRealtimeProtocol(finalWelcome, cid: cidString, into: f)
        awaitCondition {
            (try? inbox.unappliedWelcomeEventIds(accountId: self.user, scopeCid: cidString).contains(finalWelcomeId)) == true
        }
        XCTAssertFalse(f.client.isGroupLoaded(cid: cidString))

        // Invitee accepts cycle 17 invite!
        f.api.acceptedMembershipByCid[cidString] = channelRow(
            cidString,
            role: "member",
            memberCreatedAt: finalInviteAt,
            mlsEpoch: Int(peer.group.epoch())
        )
        f.api.generationEpochByCid[cidString] = Int(peer.group.epoch())
        f.api.setEvents([finalWelcome, finalMsg], scope: cidString)

        let acceptDone = expectation(description: "Final cycle 17 acceptInvite completes")
        channelUpdater.acceptInvite(cid: cid) { error in
            XCTAssertNil(error)
            acceptDone.fulfill()
        }
        wait(for: [acceptDone], timeout: 5)

        awaitCondition {
            f.repo.readiness(for: cid) == .ready && f.client.isGroupLoaded(cid: cidString)
        }

        XCTAssertEqual(f.api.externalJoinCount, 0, "Final accept after 16 rejects must join via textbook Welcome (external_join_delta == 0)")
        XCTAssertEqual(try f.client.loadGroup(with: cidString).epoch(), peer.group.epoch())

        var decryptedText: String?
        awaitCondition {
            f.db.backgroundReadOnlyContext.performAndWait {
                decryptedText = MessageDecryptDTO.load(messageId: finalMsgId, context: f.db.backgroundReadOnlyContext)?.text
            }
            return decryptedText == finalMsgText
        }
        XCTAssertEqual(decryptedText, finalMsgText)

        try assertOutgoingSendAndDecrypt(
            repo: f.repo,
            peer: peer,
            cid: cid,
            senderUserId: user,
            text: "ios-cycle-17-send-ok"
        )
    }

    func testT3b_OwnerEvictorSixteenRejectReinviteStormRealtimeAndOfflineScopeSyncGhostQueueAndCompositeAdd() throws {
        let ownerUser = "lcr-owner"
        let inviteeUser = "lcr-invitee"
        let f = try makeFixture(userId: ownerUser)
        defer { f.cleanup() }

        let cidString = "team:project:lcr-t3b-owner-storm"
        let cid = try ChannelId(cid: cidString)
        let fmt = ISO8601DateFormatter()
        let baseDate = Date(timeIntervalSince1970: 1_800_100_000)

        // Owner creates MLS group and persists channel.
        let ownerProvider = try XCTUnwrap(f.client.provider)
        let ownerIdentity = try XCTUnwrap(f.client.identity)
        let ownerGroup = try Group.createWithCid(provider: ownerProvider, founder: ownerIdentity, cid: cidString)
        try ownerGroup.saveState(provider: ownerProvider)

        let ownerRow = channelRow(cidString, role: "owner", userId: ownerUser, memberCreatedAt: fmt.string(from: baseDate))
        let ownerPayload = try decodeChannelPayload(ownerRow)
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: ownerPayload, query: nil, cache: nil)
        }

        // Separate invitee MLS provider/identity (generating fresh KeyPackages each cycle).
        let inviteeProvider = Provider()
        let inviteeIdentity = try Identity(provider: inviteeProvider, userId: inviteeUser)

        // Intercept membership mutation HTTP send so Owner commits merge atomically.
        var lastWelcome: Data?
        var lastRatchetTree: Data?
        f.repo.membershipMutationSender = { record, settle in
            lastWelcome = record.welcome
            lastRatchetTree = record.ratchetTree
            settle(nil)
        }

        let inbox = E2eeDurableInboxStore(database: f.db)
        var lastCursorTime = baseDate

        for cycle in 1...16 {
            let inviteAt = baseDate.addingTimeInterval(Double(cycle * 20))
            let rejectAt = baseDate.addingTimeInterval(Double(cycle * 20 + 5))
            lastCursorTime = rejectAt

            // Owner composites any queued pending ghost removals into addMembersWithRemovals.
            let queuedGhosts = f.repo.getPendingRemoveMemberUserIds(channelCid: cidString)
            if cycle > 1 {
                XCTAssertEqual(queuedGhosts, [inviteeUser], "Cycle \(cycle): previous rejection must have queued exactly one ghost entry")
            }

            let kp = try inviteeIdentity.keyPackage(provider: inviteeProvider)
            try f.repo.prepareMembershipAdd(
                cid: cid,
                targets: [inviteeUser],
                ghosts: queuedGhosts,
                keyPackages: [kp]
            )
            let acked = expectation(description: "Cycle \(cycle) owner composite add acked")
            XCTAssertTrue(try f.repo.resumeMembershipMutation(cid: cid, action: "add", targets: [inviteeUser]) { error in
                XCTAssertNil(error)
                acked.fulfill()
            })
            wait(for: [acked], timeout: 5)

            // Verify composite eviction kept exactly ONE leaf for invitee (zero ghost accumulation!) and cleared PendingRemoveMemberDTO.
            let currentGroup = try f.client.loadGroup(with: cidString)
            XCTAssertEqual(currentGroup.membersByUserId(userId: inviteeUser).count, 1, "Cycle \(cycle): composite add must replace ghost leaf without duplicates")
            XCTAssertTrue(f.repo.getPendingRemoveMemberUserIds(channelCid: cidString).isEmpty)

            // Save pending invitee member on Owner's local ChannelDTO before reject arrives.
            try f.db.writeAndWait { session in
                let channel = try XCTUnwrap(session.channel(cid: cid))
                let memberPayload = try JSONDecoder.default.decode(
                    MemberPayload.self,
                    from: JSONSerialization.data(withJSONObject: [
                        "user_id": inviteeUser,
                        "user": ["id": inviteeUser, "project_id": "project"],
                        "channel_role": "pending",
                        "created_at": fmt.string(from: inviteAt)
                    ])
                )
                let saved = try session.saveMember(payload: memberPayload, channelId: cid)
                channel.members.insert(saved)
            }

            if cycle % 2 == 0 {
                // Even cycles: Realtime WebSocket notification.invite_rejected.
                let wsRejectJSON: [String: Any] = [
                    "type": "notification.invite_rejected",
                    "cid": cidString,
                    "mls_enabled": true,
                    "created_at": fmt.string(from: rejectAt),
                    "user": [
                        "id": inviteeUser,
                        "project_id": "project",
                        "name": "Invitee",
                        "role": "user",
                        "created_at": fmt.string(from: inviteAt),
                        "updated_at": fmt.string(from: inviteAt)
                    ],
                    "member": [
                        "user_id": inviteeUser,
                        "user": [
                            "id": inviteeUser,
                            "project_id": "project",
                            "name": "Invitee",
                            "role": "user",
                            "created_at": fmt.string(from: inviteAt),
                            "updated_at": fmt.string(from: inviteAt)
                        ],
                        "channel_role": "rejected",
                        "created_at": fmt.string(from: inviteAt)
                    ]
                ]
                let wsEvent = try EventDecoder().decode(from: JSONSerialization.data(withJSONObject: wsRejectJSON))
                let wsDone = expectation(description: "Cycle \(cycle) WS invite_rejected processed")
                f.center.process(wsEvent) { wsDone.fulfill() }
                wait(for: [wsDone], timeout: 5)
            } else {
                // Odd cycles: Offline scope_sync invite_rejected (NO self_remove field, matching Bellboy!).
                let eventId = String(format: "00000000-0000-4000-8000-%012d", 1000 + cycle)
                let syncRejectJSON: [String: Any] = [
                    "event_id": eventId,
                    "created_at": fmt.string(from: rejectAt),
                    "type": "invite_rejected",
                    "data": [
                        "mls_enabled": true,
                        "member": [
                            "user_id": inviteeUser,
                            "user": ["id": inviteeUser, "project_id": "project"],
                            "channel_role": "rejected",
                            "created_at": fmt.string(from: inviteAt)
                        ]
                    ]
                ]
                let envelope = try JSONDecoder.default.decode(
                    E2eSyncEventEnvelope.self,
                    from: JSONSerialization.data(withJSONObject: syncRejectJSON)
                )
                _ = try inbox.persistPage(
                    accountId: ownerUser,
                    scopeCid: cidString,
                    events: [envelope],
                    hasMore: false,
                    nextCursor: ScopeSyncCursorPayload(createdAt: fmt.string(from: rejectAt), eventId: eventId)
                )
                f.repo.scheduleDurableDrain(cid: cid, cidString: cidString, resetProtocolBlock: true)
            }

            awaitCondition {
                f.repo.getPendingRemoveMemberUserIds(channelCid: cidString) == [inviteeUser]
            }
        }

        // Cycle 17: Owner performs final composite add -> Invitee accepts Welcome & exchanges encrypted messages!
        let finalGhosts = f.repo.getPendingRemoveMemberUserIds(channelCid: cidString)
        XCTAssertEqual(finalGhosts, [inviteeUser])
        let finalKp = try inviteeIdentity.keyPackage(provider: inviteeProvider)
        try f.repo.prepareMembershipAdd(
            cid: cid,
            targets: [inviteeUser],
            ghosts: finalGhosts,
            keyPackages: [finalKp]
        )
        let finalAck = expectation(description: "Cycle 17 final composite add acked")
        XCTAssertTrue(try f.repo.resumeMembershipMutation(cid: cid, action: "add", targets: [inviteeUser]) { error in
            XCTAssertNil(error)
            finalAck.fulfill()
        })
        wait(for: [finalAck], timeout: 5)

        let finalOwnerGroup = try f.client.loadGroup(with: cidString)
        XCTAssertEqual(finalOwnerGroup.membersByUserId(userId: inviteeUser).count, 1)
        XCTAssertTrue(f.repo.getPendingRemoveMemberUserIds(channelCid: cidString).isEmpty)

        // Invitee joins via textbook Welcome from Cycle 17!
        let ratchetTree = try RatchetTree.fromBytes(data: XCTUnwrap(lastRatchetTree))
        let inviteeGroup = try Group.joinWithWelcome(
            provider: inviteeProvider,
            welcome: XCTUnwrap(lastWelcome),
            ratchetTree: ratchetTree
        )
        XCTAssertEqual(inviteeGroup.epoch(), finalOwnerGroup.epoch())

        // Bidirectional encrypt/decrypt check!
        let msgId = UUID().uuidString.lowercased()
        let ownerSendReq = MessageRequestBody(
            id: msgId,
            user: UserRequestBody(id: ownerUser, name: nil, imageURL: nil),
            text: "owner-after-16-rejects"
        )
        let ownerIntent = try f.repo.prepareOutgoingSend(
            ownerSendReq,
            payload: E2ePayload(text: "owner-after-16-rejects", attachments: [], stickerUrl: nil),
            cid: cid
        )
        let decryptedByInvitee = try inviteeGroup.processMessage(
            provider: inviteeProvider,
            msg: XCTUnwrap(ownerIntent.ciphertext)
        )
        let decodedByInvitee = try JSONDecoder().decode(E2ePayload.self, from: try XCTUnwrap(decryptedByInvitee.content))
        XCTAssertEqual(decodedByInvitee.text, "owner-after-16-rejects")

        let replyBytes = try JSONEncoder().encode(E2ePayload(text: "invitee-after-16-rejects", attachments: [], stickerUrl: nil))
        let replyCipher = try inviteeGroup.createMessage(provider: inviteeProvider, sender: inviteeIdentity, plaintext: replyBytes)
        let reloadedOwnerGroup = try f.client.loadGroup(with: cidString)
        let decryptedByOwner = try reloadedOwnerGroup.processMessage(provider: ownerProvider, msg: replyCipher)
        let decodedByOwner = try JSONDecoder().decode(E2ePayload.self, from: try XCTUnwrap(decryptedByOwner.content))
        XCTAssertEqual(decodedByOwner.text, "invitee-after-16-rejects")
        _ = lastCursorTime
    }
}
