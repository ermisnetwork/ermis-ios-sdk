import XCTest
import CoreData
import open_mls_ios
import CryptoKit
import UserNotifications
@testable import ErmisChat

final class FirstLoginReadinessTests: XCTestCase {
    private let user = "bootstrap-fixture"
    private func row(_ id: String, parent: String? = nil, scope: String? = nil,
                     role: String? = "member", encrypted: Bool = true, blocked: Bool = false,
                     topics: [[String: Any]] = []) -> [String: Any] {
        var channel: [String: Any] = ["cid": id, "type": parent == nil ? (id.hasPrefix("messaging:") ? "messaging" : "team") : "topic",
            "created_at": "2026-11-19T00:00:00Z", "updated_at": "2026-11-19T00:00:00Z",
            "mls_enabled": encrypted]
        channel["gate"] = parent != nil && scope == id
        channel["topics_enabled"] = !topics.isEmpty
        channel["parent_cid"] = parent; channel["e2ee_group_id"] = scope
        var result: [String: Any] = ["channel": channel, "messages": [], "read": [], "topics": topics]
        if let role { result["membership"] = ["user_id": user, "user": ["id": user, "project_id": "project"],
            "channel_role": role, "blocked": blocked, "banned": false, "created_at": "2026-11-19T00:00:00Z"] }
        return result
    }
    private func payload(_ rows: [[String: Any]]) throws -> ChannelListPayload {
        try JSONDecoder.default.decode(ChannelListPayload.self, from: JSONSerialization.data(withJSONObject: ["channels": rows]))
    }
    private func database(_ kind: DatabaseContainer.Kind = .inMemory) throws -> DatabaseContainer {
        let db = DatabaseContainer(kind: kind, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !db.persistentStoreCoordinator.persistentStores.isEmpty }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        return db
    }
    private final class SecureStore: MlsDeviceIdSecureStoring {
        var values: [String: String] = [:]
        func load(userId: String) throws -> String? { values[userId] }
        func save(deviceId: String, userId: String) throws { values[userId] = deviceId }
        func remove(userId: String) throws { values.removeValue(forKey: userId) }
    }
    private final class API: APIClient {
        let lock = NSLock()
        var roots: [[String: Any]] = [], topics: [[String: Any]] = []
        var failures = Set<String>(), blocked = Set<String>(), syncFailures = Set<String>()
        private var discoveries: [String: Int] = [:]
        private var offsets: [String: [Int]] = [:]
        private var joins = 0
        private var syncScopeHistory: [Set<String>] = []
        var synced: [Set<String>] { lock.lock(); defer { lock.unlock() }; return syncScopeHistory }
        var holdTopicPage = false
        var topicReply: (() -> Void)?
        var holdScope: String?
        var scopeReply: (() -> Void)?
        var holdSyncScope: String?
        var holdSyncAfter = 0
        var heldSyncFailure = false
        var syncReply: (() -> Void)?
        var events: [String: [[String: Any]]] = [:]
        var groupInfo: [String: Any]?
        var acceptedMembership: [String: Any]?
        var acceptRequests: [ChannelId] = []
        var holdAccept = false
        var acceptReply: (() -> Void)?
        var onSubmission: (([String: Any]) throws -> Void)?
        var syncPayload: ((E2eSyncRequestBody) -> [String: Any])?
        var onScopeSync: ((E2eSyncRequestBody) -> Void)?
        var submitted: [String: Any]?
        var holdSubmission = false, holdReceipt = false
        var receiptAcceptedAt: UInt64?
        private var k11Heads = 0
        var k11HeadReads: Int { lock.lock(); defer { lock.unlock() }; return k11Heads }
        var onK11Head: (() throws -> [String: Any])?
        var holdK11Refresh = false
        var k11HeadReply: (() -> Void)?
        var onK11Post: (([String: Any], Int) throws -> Error)?
        var onK11Receipt: ((String, [String: Any]?) -> [String: Any])?
        var corruptReceiptContext = false
        var submitReply: (() -> Void)?, receiptReply: (() -> Void)?
        let commitEventId = "00000000-0000-4000-8000-000000000010"
        func setEvents(_ rows: [[String: Any]], scope: String) {
            // Match Bellboy scope_sync_event_from_send_event: protocol transport retains
            // route and server event identity inside ProtocolSyncData as well as its wrapper.
            // The WS normalizer constructs this exact shape; do not hide mismatches by
            // relaxing the product inbox's immutable-payload comparison.
            let canonical = rows.map { row -> [String: Any] in
                guard row["type"] as? String == "protocol", var data = row["data"] as? [String: Any] else { return row }
                var result = row
                result["cid"] = scope
                data["event_id"] = row["event_id"]
                data["created_at"] = row["created_at"]
                result["data"] = data
                return result
            }
            lock.lock(); events[scope] = canonical; lock.unlock()
        }
        var discovered: [String: Int] { lock.lock(); defer { lock.unlock() }; return discoveries }
        var pages: [String: [Int]] { lock.lock(); defer { lock.unlock() }; return offsets }
        var externalJoins: Int { lock.lock(); defer { lock.unlock() }; return joins }
        override func request<Response: Decodable>(endpoint: Endpoint<Response>, completion: @escaping (Result<Response, Error>) -> Void) {
            func reply(_ object: [String: Any]) {
                do { completion(.success(try JSONDecoder.default.decode(Response.self, from: JSONSerialization.data(withJSONObject: object)))) }
                catch { completion(.failure(error)) }
            }
            switch endpoint.path {
            case .invite(let cid, let type) where type == "accept":
                lock.lock(); acceptRequests.append(cid); let shouldHold = holdAccept; lock.unlock()
                let send = { reply([:]) }
                if shouldHold { lock.lock(); acceptReply = send; lock.unlock() } else { send() }
            case .updateChannel:
                if let acceptedMembership { reply(acceptedMembership) }
                else { completion(.failure(ClientError("No fixture membership response"))) }
            case .channels:
                guard let query = endpoint.body as? ChannelListQuery,
                      let encoded = try? JSONEncoder.ermis.encode(query),
                      let body = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
                      let filter = body["filter_conditions"] as? [String: Any] else {
                    completion(.failure(ClientError("Invalid metadata fixture query"))); return
                }
                let isTopics = filter["type"] as? [String] == ["topic"]
                let kind = isTopics ? "topics" : "roots"
                let source = isTopics ? topics : roots, offset = query.pagination.offset
                lock.lock(); offsets[kind, default: []].append(offset); lock.unlock()
                let send = { reply(["channels": Array(source.dropFirst(offset).prefix(query.pagination.pageSize))]) }
                if isTopics && holdTopicPage { lock.lock(); topicReply = send; lock.unlock() } else { send() }
            case .mlsGeneration(let cid):
                lock.lock(); discoveries[cid.rawValue, default: 0] += 1; lock.unlock()
                let send = {
                    if self.failures.contains(cid.rawValue) { completion(.failure(URLError(.notConnectedToInternet))); return }
                    reply(["group_generation": 0, "current_epoch": 0, "membership_version": "fixture",
                        "state": "activated", "reason": "delivery_pending", "retryable": false,
                        "incident_id": self.blocked.contains(cid.rawValue) ? "00000000-0000-4000-8000-000000000001" as Any : NSNull(), "recovery_action": self.blocked.contains(cid.rawValue) ? "manual_intervention_required" : "none",
                        "recovery_revision": "1", "repair_retry_until": NSNull(),
                        "capability": ["protocol_version": 1, "automatic_enabled": false,
                            "repair_timeout_seconds": 900, "max_group_info_bytes": 1048576,
                            "max_ratchet_tree_bytes": 1048576, "max_welcome_recipients": 200, "max_welcome_bytes": 6291456]])
                }
                if holdScope == cid.rawValue { lock.lock(); scopeReply = send; lock.unlock() } else { send() }
            case .e2eSync:
                guard let body = endpoint.body as? E2eSyncRequestBody else { completion(.failure(ClientError("Invalid sync fixture"))); return }
                onScopeSync?(body)
                if !syncFailures.isDisjoint(with: body.cursors.keys) { completion(.failure(URLError(.notConnectedToInternet))); return }
                var scopes: [String: Any] = [:]
                lock.lock()
                syncScopeHistory.append(Set(body.cursors.keys))
                if let syncPayload {
                    let ordinal = syncScopeHistory.count
                    lock.unlock()
                    let response = syncPayload(body), send = { reply(response) }
                    if let scope = holdSyncScope, ordinal > holdSyncAfter, body.cursors[scope] != nil {
                        lock.lock(); syncReply = send; lock.unlock()
                    } else { send() }
                    return
                }
                for (cid, cursor) in body.cursors {
                    let page = events[cid] ?? []
                    let next: [String: Any] = ["created_at": page.last?["created_at"] ?? cursor.createdAt,
                        "event_id": page.last?["event_id"] ?? cursor.eventId]
                    scopes[cid] = ["events": page, "has_more": false, "next_cursor": page.isEmpty ? NSNull() as Any : next]
                }
                lock.unlock()
                let send = {
                    if self.heldSyncFailure { completion(.failure(URLError(.notConnectedToInternet))) }
                    else { reply(["channels": scopes]) }
                }
                if let holdSyncScope, body.cursors[holdSyncScope] != nil {
                    lock.lock(); syncReply = send; lock.unlock()
                } else { send() }
            case .getGroupInfo:
                if let onK11Head {
                    lock.lock(); k11Heads += 1; let shouldHold = holdK11Refresh && k11Heads > 1; lock.unlock()
                    do {
                        let head = try onK11Head()
                        if shouldHold {
                            lock.lock(); k11HeadReply = { reply(head) }; lock.unlock()
                        } else { reply(head) }
                    } catch { completion(.failure(error)) }
                    return
                }
                if let groupInfo { reply(groupInfo) } else { completion(.failure(ClientError("No fixture GroupInfo"))) }
            case .externalJoin:
                do {
                    let bytes = try XCTUnwrap(endpoint.body as? Data)
                    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                    if let onK11Post {
                        lock.lock(); joins += 1; submitted = object; let ordinal = joins; lock.unlock()
                        completion(.failure(try onK11Post(object, ordinal)))
                        return
                    }
                    try onSubmission?(object)
                    lock.lock(); joins += 1; submitted = object; lock.unlock()
                    let send = { completion(.failure(URLError(.timedOut))) }
                    if holdSubmission { lock.lock(); submitReply = send; lock.unlock() } else { send() }
                } catch { completion(.failure(error)) }
            case .mlsControl(let path) where path.contains("/external_join/operations/"):
                let operation = String(path.split(separator: "/").last ?? "")
                let receiptCid = (groupInfo?["channel"] as? [String: Any])?["cid"] as? String ?? ""
                lock.lock(); let saved = submitted; lock.unlock()
                if let onK11Receipt { reply(onK11Receipt(operation, saved)); return }
                let send = {
                    guard let saved else { reply(["version": 1, "operation_id": operation, "cid": receiptCid, "state": "outcome_unknown"]); return }
                    let hash: (String) -> String = { key in
                        let data = (saved[key] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
                        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    }
                    var accepted: [String: Any] = ["version": 1, "operation_id": operation,
                        "cid": receiptCid,
                        "state": "accepted", "group_generation": saved["group_generation"] ?? 0,
                        "epoch": saved["epoch"] ?? 0, "commit_sha256": hash("commit"),
                        "group_info_sha256": hash("group_info"), "event_id": self.commitEventId]
                    if let at = self.receiptAcceptedAt {
                        accepted["acceptance_context"] = ["version": 1, "event_id": self.commitEventId, "cid": receiptCid,
                            "group_generation": saved["group_generation"] ?? 0, "epoch": saved["epoch"] ?? 0,
                            "accepted_at": at, "payload_sha256": self.corruptReceiptContext ? String(repeating: "0", count: 64) : hash("commit"),
                            "provenance": "bellboy_transition_v1"]
                    }
                    reply(accepted)
                }
                if saved != nil && holdReceipt { lock.lock(); receiptReply = send; lock.unlock() } else { send() }
            default:
                if endpoint.path.value.contains("external_join") { lock.lock(); joins += 1; lock.unlock() }
                completion(.failure(ClientError("Unselected fixture endpoint")))
            }
        }
    }
    private final class CountingMlsClient: MlsClient {
        private let loadLock = NSLock()
        private var loads = 0
        var groupLoads: Int { loadLock.lock(); defer { loadLock.unlock() }; return loads }
        override func loadGroup(with cid: String) throws -> Group {
            loadLock.lock(); loads += 1; loadLock.unlock()
            return try super.loadGroup(with: cid)
        }
    }
    private struct Fixture {
        let db: DatabaseContainer
        let client: CountingMlsClient
        let root: URL
        let defaults: UserDefaults
        let devices: MlsDeviceIdStore
        let api: API
        let repo: E2eRepository
        let updater: ChannelListUpdater
        let center: EventNotificationCenter
    }
    private func fixture(rows: [[String: Any]], topics: [[String: Any]] = [], groups: [String], store: DatabaseContainer? = nil,
                         prepare: ((MlsClient) throws -> Void)? = nil) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("full-bootstrap-" + UUID().uuidString)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "full-bootstrap-" + UUID().uuidString))
        let devices = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: SecureStore())
        let client = CountingMlsClient(storageFolderURL: root, deviceIdStore: devices, userDefaults: defaults, importLegacyStorage: false)
        try client.setup(with: user)
        for cid in groups {
            let provider = try XCTUnwrap(client.provider)
            let group = try Group.createWithCid(provider: provider, founder: XCTUnwrap(client.identity), cid: cid)
            try group.saveState(provider: provider)
        }
        try prepare?(client)
        let db = try store ?? database(), base = try XCTUnwrap(URL(string: "https://bootstrap-fixture.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder(), config = URLSessionConfiguration.ephemeral
        let api = API(sessionConfiguration: config, requestEncoder: encoder, requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config)))
        api.roots = rows; api.topics = topics
        let center = EventNotificationCenter(database: db)
        center.add(middlewares: [EventDataProcessorMiddleware(), TypingStartCleanupMiddleware(emitEvent: { [weak center] in center?.process($0) }),
            ChannelReadUpdaterMiddleware(newProcessedMessageIds: { [weak center] in center?.newMessageIds ?? [] }),
            UserTypingStateUpdaterMiddleware(), ChannelTopicEventMiddleware(), ChannelTruncatedEventMiddleware(),
            MemberEventMiddleware(), UserChannelBanEventsMiddleware(), UserWatchingEventMiddleware(), UserUpdateMiddleware(),
            ChannelVisibilityEventMiddleware(), EventDTOConverterMiddleware()])
        let repo = E2eRepository(database: db, eventNotificationCenter: center, mlsClient: client, apiClient: api)
        return Fixture(db: db, client: client, root: root, defaults: defaults, devices: devices, api: api, repo: repo, updater: ChannelListUpdater(database: db, apiClient: api, e2eRepository: repo), center: center)
    }
    private func query() -> ChannelListQuery {
        var query = ChannelListQuery(filter: .allChannels(memberId: user, projectId: "project"), pageSize: 5)
        query.shouldLoadAllChannels = true; query.sessionReadinessProjectId = "project"
        return query
    }
    private func awaitState(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line,
                            _ condition: @escaping () -> Bool) {
        let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 8), .completed, file: file, line: line)
    }

    private final class Peer {
        let provider = Provider()
        let identity: Identity
        let group: Group
        let cid: String
        init(_ cid: String) throws {
            self.cid = cid; identity = try Identity(provider: provider, userId: "fixture-peer")
            group = try Group.createWithCid(provider: provider, founder: identity, cid: cid)
            try group.saveState(provider: provider)
        }
        func message(_ id: String, at: String, text: String, msgSeq: UInt64? = nil) throws -> [String: Any] {
            let body = try JSONEncoder().encode(E2ePayload(text: text, attachments: [], stickerUrl: nil))
            // The current text-only lane uses empty AAD. Nonempty authenticated metadata
            // is reserved for forwarding/attachments and must not be fabricated by a fixture.
            let cipher = try group.createMessage(provider: provider, sender: identity, plaintext: body)
            try group.saveState(provider: provider)
            var data: [String: Any] = ["id": id, "cid": cid, "type": "regular", "content_type": "mls", "text": "",
                "created_at": at, "updated_at": at, "user": ["id": "fixture-peer", "project_id": "project"],
                "mls_ciphertext": cipher.base64EncodedString(), "mls_epoch": group.epoch(), "group_generation": 0,
                "e2ee_group_id": cid]
            if let msgSeq { data["msg_seq"] = msgSeq }
            return ["event_id": id, "created_at": at, "type": "application", "data": data]
        }
        func welcome(_ client: MlsClient, user: String, at: String, keyPackage: KeyPackage? = nil) throws -> ([String: Any], Data, RatchetTree) {
            let target = try keyPackage ?? KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
            let add = try group.addMembers(provider: provider, sender: identity, newMembers: [target])
            try group.mergePendingCommit(provider: provider); try group.saveState(provider: provider)
            let welcome = try XCTUnwrap(add.welcome), tree = group.exportRatchetTree()
            let event: [String: Any] = ["event_id": "00000000-0000-4000-8000-000000000002", "created_at": at, "type": "protocol",
                "data": ["type": "welcome", "epoch": group.epoch(), "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"], "created_at": at,
                    "target_user_ids": [user], "target_device_ids": [try XCTUnwrap(client.currentDeviceId)],
                    "welcome": welcome.base64EncodedString(), "ratchet_tree": tree.toBytes().base64EncodedString()]]
            return (event, welcome, tree)
        }
    }
    private func injectSocket(_ event: [String: Any], into f: Fixture) throws {
        let message = try XCTUnwrap(event["data"] as? [String: Any])
        let bytes = try JSONSerialization.data(withJSONObject: ["type": "message.new", "cid": message["cid"] ?? "",
            "message": message, "user": ["id": "fixture-peer", "project_id": "project"], "created_at": event["created_at"] ?? ""])
        let received = try EventDecoder().decode(from: bytes)
        let saved = expectation(description: "Socket event persists without opening a channel")
        f.center.process(received) { saved.fulfill() }
        wait(for: [saved], timeout: 5)
    }
    private func injectProtocol(_ envelope: [String: Any], cid: String, into f: Fixture) throws {
        let wire: [String: Any] = ["type": "protocol", "cid": cid,
            "event_id": try XCTUnwrap(envelope["event_id"]), "created_at": try XCTUnwrap(envelope["created_at"]),
            "protocol_data": try XCTUnwrap(envelope["data"])]
        let payload = try JSONDecoder.default.decode(EventPayload.self, from: JSONSerialization.data(withJSONObject: wire))
        var event = try MLSEvent(cid: ChannelId(cid: cid), parentCid: nil, topicCids: [], user: nil,
            mlsProtocol: XCTUnwrap(payload.mlsProtocol), createdAt: XCTUnwrap(payload.createdAt))
        event.protocolEnvelope = try XCTUnwrap(payload.mlsSyncEnvelope)
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: event)
    }
    private func hasPlaintext(_ f: Fixture, id: String, text: String) -> Bool {
        var found = false
        let context = f.db.backgroundReadOnlyContext
        context.performAndWait { found = MessageDTO.load(id: id, context: context)?.decryptedMessage?.text == text }
        return found
    }
    private func releaseHead(_ f: Fixture) {
        f.api.lock.lock(); let reply = f.api.scopeReply; f.api.scopeReply = nil; f.api.lock.unlock(); reply?()
    }

    private final class HeldProtocolDatabase: DatabaseContainer {
        var holdEventId: String?
        var entered: XCTestExpectation?
        let resume = DispatchSemaphore(value: 0)
        override func writeAndWait(_ actions: (DatabaseSession) throws -> Void, file: StaticString = #fileID, line: UInt = #line) throws {
            try super.writeAndWait({ session in
                try actions(session)
                guard let id = self.holdEventId, let context = session as? NSManagedObjectContext else { return }
                let request = NSFetchRequest<E2eeInboxEventDTO>(entityName: E2eeInboxEventDTO.entityName)
                request.predicate = NSPredicate(format: "eventId == %@ AND protocolCiphertextHash != nil AND mlsStatePersisted == NO", id)
                guard try !context.fetch(request).isEmpty else { return }
                self.holdEventId = nil; self.entered?.fulfill()
                XCTAssertEqual(self.resume.wait(timeout: .now() + 3), .success)
            }, file: file, line: line)
        }
    }

    func testRealtimePeerCommitAppliesWithoutSyncAndPreservesOfflineCursors() throws {
        let cid = "team:project:direct-realtime", peer = try Peer(cid)
        let timestamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(60))
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: timestamp)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree)
        })
        let commit = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
        try peer.group.mergePendingCommit(provider: peer.provider)
        try peer.group.saveState(provider: peer.provider)
        let id = "12345678-1234-4234-8234-123456789012"
        let wire: [String: Any] = ["type": "protocol", "cid": cid, "event_id": id, "created_at": timestamp,
            "protocol_data": ["type": "commit", "epoch": peer.group.epoch(), "group_generation": 0,
                "user": ["id": "fixture-peer", "project_id": "project"], "device_id": "peer-device",
                "commit": commit.commit.base64EncodedString()]]
        let payload = try JSONDecoder.default.decode(EventPayload.self, from: JSONSerialization.data(withJSONObject: wire))
        var event = try MLSEvent(cid: ChannelId(cid: cid), parentCid: nil, topicCids: [], user: nil,
            mlsProtocol: XCTUnwrap(payload.mlsProtocol), createdAt: XCTUnwrap(payload.createdAt))
        event.protocolEnvelope = try XCTUnwrap(payload.mlsSyncEnvelope)
        let controller = EventsController(notificationCenter: f.center)
        var unbound = event; unbound.protocolEnvelope = nil
        f.repo.eventsController(controller, didReceiveEvent: unbound)
        f.repo.eventsController(controller, didReceiveEvent: event)
        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) {
            (try? inbox.commitPersistenceProof(accountId: self.user, scopeCid: cid, eventId: id)?.mlsStatePersisted) == true
                && (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).isEmpty) == true
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        XCTAssertTrue(f.api.synced.isEmpty)
        XCTAssertNil(try inbox.fetchCursor(accountId: user, scopeCid: cid))
        XCTAssertNil(try inbox.applyCursor(accountId: user, scopeCid: cid))
        XCTAssertTrue(try inbox.loadPendingEvents(accountId: user, scopeCid: cid).isEmpty)
    }

    func testRealtimePredecessorUnblocksRetainedGapWithoutSync() throws {
        let cid = "team:project:realtime-order", peer = try Peer(cid)
        let base = Date().addingTimeInterval(60), formatter = ISO8601DateFormatter()
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: formatter.string(from: base))
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree)
        })
        func next(_ index: Int) throws -> MLSEvent {
            let commit = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
            try peer.group.mergePendingCommit(provider: peer.provider); try peer.group.saveState(provider: peer.provider)
            let wire: [String: Any] = ["type": "protocol", "cid": cid,
                "event_id": String(format: "12345678-1234-4234-8234-%012d", index),
                "created_at": formatter.string(from: base.addingTimeInterval(Double(index))),
                "protocol_data": ["type": "commit", "epoch": peer.group.epoch(), "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"], "device_id": "peer-device",
                    "commit": commit.commit.base64EncodedString()]]
            let payload = try JSONDecoder.default.decode(EventPayload.self, from: JSONSerialization.data(withJSONObject: wire))
            var event = try MLSEvent(cid: ChannelId(cid: cid), parentCid: nil, topicCids: [], user: nil,
                mlsProtocol: XCTUnwrap(payload.mlsProtocol), createdAt: XCTUnwrap(payload.createdAt))
            event.protocolEnvelope = try XCTUnwrap(payload.mlsSyncEnvelope); return event
        }
        let first = try next(20), second = try next(21)
        let controller = EventsController(notificationCenter: f.center), inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.eventsController(controller, didReceiveEvent: second)
        awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).count) == 1 }
        f.repo.eventsController(controller, didReceiveEvent: first)
        awaitState(f) { (try? self.fEpoch(f, cid: cid)) == peer.group.epoch() && (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).isEmpty) == true }
        XCTAssertTrue(f.api.synced.isEmpty)
        XCTAssertNil(try inbox.fetchCursor(accountId: user, scopeCid: cid))
    }

    private func fEpoch(_ f: Fixture, cid: String) throws -> UInt64 { try f.client.loadGroup(with: cid).epoch() }

    func testRealtimeCommitBeforeScopeJoinedRetainsEnvelopeWithoutSync() throws {
        let cid = "team:project:queued-realtime", id = "12345678-1234-4234-8234-123456789014"
        let f = try fixture(rows: [row(cid)], groups: [])
        let wire: [String: Any] = ["type": "protocol", "cid": cid, "event_id": id,
            "created_at": "2026-11-22T00:00:00Z", "protocol_data": ["type": "commit", "epoch": 2,
                "user": ["id": "peer", "project_id": "project"], "device_id": "peer-device", "commit": "AQID"]]
        let payload = try JSONDecoder.default.decode(EventPayload.self, from: JSONSerialization.data(withJSONObject: wire))
        var event = try MLSEvent(cid: ChannelId(cid: cid), parentCid: nil, topicCids: [], user: nil,
            mlsProtocol: XCTUnwrap(payload.mlsProtocol), createdAt: XCTUnwrap(payload.createdAt))
        event.protocolEnvelope = try XCTUnwrap(payload.mlsSyncEnvelope)
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: event)
        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).count) == 1 }
        XCTAssertTrue(f.api.synced.isEmpty)
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        XCTAssertNil(try inbox.fetchCursor(accountId: user, scopeCid: cid))
        XCTAssertNil(try inbox.commitPersistenceProof(accountId: user, scopeCid: cid, eventId: id))
    }

    func testRealtimeEnvelopeRequiresServerIdentityAndMatchesScopeSyncBytes() throws {
        let id = "12345678-1234-4234-8234-123456789013", time = "2026-11-22T00:00:00.123456Z"
        let protocolData: [String: Any] = ["type": "commit", "epoch": 2, "user": ["id": "peer", "project_id": "project"], "commit": "AQID"]
        var wire: [String: Any] = ["type": "protocol", "cid": "team:project:wire", "event_id": id, "created_at": time, "protocol_data": protocolData]
        func decode() throws -> EventPayload { try JSONDecoder.default.decode(EventPayload.self, from: JSONSerialization.data(withJSONObject: wire)) }
        let realtime = try XCTUnwrap(decode().mlsSyncEnvelope)
        var data = protocolData; data["event_id"] = id; data["created_at"] = time
        let sync: [String: Any] = ["type": "protocol", "cid": "team:project:wire", "event_id": id, "created_at": time, "data": data]
        let canonical = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: JSONSerialization.data(withJSONObject: sync))
        XCTAssertEqual(realtime.rawEnvelope, canonical.rawEnvelope)
        wire.removeValue(forKey: "event_id")
        XCTAssertNil(try decode().mlsSyncEnvelope)
    }

    func testReadyWaitsForAllDurablePrefixTurnsIncludingProtocolAfterLargeTimestampBucket() throws {
        // Protocol acceptance must fall inside newly generated leaf lifetimes.
        let base = Date().addingTimeInterval(60), formatter = ISO8601DateFormatter()
        let times = (0...3).map { formatter.string(from: base.addingTimeInterval(Double($0))) }
        let cid = "team:project:prefix-turns", peer = try Peer(cid)
        let db = HeldProtocolDatabase(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !db.persistentStoreCoordinator.persistentStores.isEmpty }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        let f = try fixture(rows: [row(cid)], groups: [], store: db, prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: times[0])
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree)
        })
        let page = try (1...150).map { try peer.message(String(format: "00000000-0000-4000-8000-%012d", $0),
            at: times[1], text: "fixture-prefix") }
        let extra = Provider(), identity = try Identity(provider: extra, userId: "fixture-extra")
        let bundle = try peer.group.addMembers(provider: peer.provider, sender: peer.identity, newMembers: [identity.keyPackage(provider: extra)])
        try peer.group.mergePendingCommit(provider: peer.provider); try peer.group.saveState(provider: peer.provider)
        let commitId = "10000000-0000-4000-8000-000000000001", postId = "20000000-0000-4000-8000-000000000001"
        let commit: [String: Any] = ["event_id": commitId, "created_at": times[2], "type": "protocol",
            "data": ["type": "commit", "epoch": peer.group.epoch(), "group_generation": 0,
                "created_at": times[2], "commit": bundle.commit.base64EncodedString(),
                "user": ["id": "fixture-peer", "project_id": "project"]]]
        let post = try peer.message(postId, at: times[3], text: "fixture-after-prefix")
        f.api.syncPayload = { body in
            let cursor = body.cursors[cid]?.eventId ?? ""
            let tail = cursor == page.last?["event_id"] as? String
            let events = cursor == postId ? [] : tail ? [commit, post] : page
            return ["channels": [cid: ["events": events, "has_more": !tail && cursor != postId,
                "next_cursor": ["created_at": tail || cursor == postId ? times[3] : times[1],
                    "event_id": tail || cursor == postId ? postId : page.last?["event_id"] ?? ""]]]]
        }
        let entered = expectation(description: "Protocol behind the first100 applications is reached")
        db.holdEventId = commitId; db.entered = entered
        defer { db.resume.signal() }
        f.api.holdScope = cid; f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.totalChannels == 1 && f.api.discovered[cid] == 1 }
        releaseHead(f)
        wait(for: [entered], timeout: 8)
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 0, "A barrier before the remaining durable turn is not current messaging readiness")
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.status, "running")
        db.resume.signal()
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 1 }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        let inbox = E2eeDurableInboxStore(database: db)
        XCTAssertTrue(try inbox.loadPendingEvents(accountId: user, scopeCid: cid).isEmpty)
        XCTAssertEqual(try inbox.applyCursor(accountId: user, scopeCid: cid)?.eventId, postId)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testQueuedExistingGroupReceivesAndProjectsExactlyOnceBeforeItsBootstrapTurnAndAfterReady() throws {
        // Protocol acceptance must fall inside newly generated leaf lifetimes.
        let base = Date().addingTimeInterval(60), formatter = ISO8601DateFormatter()
        let times = (0...3).map { formatter.string(from: base.addingTimeInterval(Double($0))) }
        let ids = (0..<8).map { "team:project:scope-\($0)" }, tail = "team:project:scope-7"
        let peer = try Peer(tail)
        let f = try fixture(rows: ids.map { row($0) }, groups: Array(ids.dropLast()), prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: times[1])
            _ = try client.joinWithWelcome(cid: tail, welcome: welcome, ratchetTree: tree)
        })
        f.api.holdScope = ids[0]; f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        let id = "00000000-0000-4000-8000-000000000003"
        let extra = Provider(), extraIdentity = try Identity(provider: extra, userId: "fixture-extra-peer")
        let add = try peer.group.addMembers(provider: peer.provider, sender: peer.identity,
            newMembers: [extraIdentity.keyPackage(provider: extra)])
        try peer.group.mergePendingCommit(provider: peer.provider); try peer.group.saveState(provider: peer.provider)
        let catchup: [String: Any] = ["event_id": "00000000-0000-4000-8000-000000000002", "created_at": times[1], "type": "protocol",
            "data": ["type": "commit", "epoch": peer.group.epoch(), "group_generation": 0,
                "created_at": times[1], "commit": add.commit.base64EncodedString(),
                "user": ["id": "fixture-peer", "project_id": "project"]]]
        let event = try peer.message(id, at: times[2], text: "fixture-queued")
        f.api.setEvents([catchup, event], scope: tail)
        try injectSocket(event, into: f)
        try injectProtocol(catchup, cid: tail, into: f)
        awaitState(f) { self.hasPlaintext(f, id: id, text: "fixture-queued") }
        XCTAssertTrue(f.api.synced.isEmpty, "Realtime Commit repairs retained ciphertext locally while bootstrap head is held")
        XCTAssertNil(f.api.discovered[tail], "Realtime intake does not wait for the tail's bootstrap turn")
        try injectSocket(event, into: f)
        releaseHead(f)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 8 }
        XCTAssertEqual(f.api.externalJoins, 0)
        let nextId = "00000000-0000-4000-8000-000000000004"
        let next = try peer.message(nextId, at: times[3], text: "fixture-ready")
        f.api.setEvents([catchup, event, next], scope: tail); try injectSocket(next, into: f)
        awaitState(f) { self.hasPlaintext(f, id: nextId, text: "fixture-ready") }
        try f.db.writeAndWait { session in
            let message = try XCTUnwrap(session.message(id: id))
            XCTAssertEqual(try message.asModel().text, "fixture-queued")
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
            request.predicate = NSPredicate(format: "id == %@", id)
            XCTAssertEqual(try context.count(for: request), 1)
        }
    }

    func testQueuedMissingGroupRetainsPreJoinCiphertextThenProcessesWelcomeBeforeAnyExternalJoin() throws {
        let ids = (0..<8).map { "team:project:scope-\($0)" }, tail = "team:project:scope-7"
        let peer = try Peer(tail), preId = "00000000-0000-4000-8000-000000000001"
        let pre = try peer.message(preId, at: "2026-11-19T00:00:00.100Z", text: "fixture-pre-join")
        var welcome: [String: Any] = [:]
        let f = try fixture(rows: ids.map { row($0) }, groups: Array(ids.dropLast()), prepare: { client in
            welcome = try peer.welcome(client, user: self.user, at: "2026-11-19T00:00:01Z").0
        })
        f.api.holdScope = ids[0]; f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        f.api.setEvents([pre], scope: tail); try injectSocket(pre, into: f)
        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) {
            var retained = false
            let context = f.db.backgroundReadOnlyContext
            context.performAndWait { retained = MessageDTO.load(id: preId, context: context)?.encryptedData != nil }
            return retained
        }
        XCTAssertTrue(f.api.synced.isEmpty, "Missing-group realtime intake must retain ciphertext without an offline request")
        XCTAssertFalse(hasPlaintext(f, id: preId, text: "fixture-pre-join"))
        let postId = "00000000-0000-4000-8000-000000000003"
        let post = try peer.message(postId, at: "2026-11-19T00:00:02Z", text: "fixture-after-welcome")
        f.api.setEvents([pre, welcome, post], scope: tail); try injectSocket(post, into: f)
        try injectProtocol(welcome, cid: tail, into: f)
        awaitState(f) { self.hasPlaintext(f, id: postId, text: "fixture-after-welcome") }
        XCTAssertTrue(f.api.synced.isEmpty, "Welcome locally resumes the retained message before session catch-up")
        releaseHead(f)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 8 }
        XCTAssertEqual(f.api.externalJoins, 0, "A valid Welcome wins; bootstrap must not construct an External Join")
        XCTAssertEqual(try inbox.loadApplicationEvents(accountId: user, scopeCid: tail, disposition: .preJoinHistorical).map(\.eventId), [preId])
        XCTAssertFalse(hasPlaintext(f, id: preId, text: "fixture-pre-join"), "An eventual join is not historical decryption entitlement")
    }

    func testIncomingExternalCommitDuringSubmitAndReceiptReconcileRetainsProtocolUntilActivation() throws {
        let ids = (0..<8).map { "team:project:scope-\($0)" }, tail = "team:project:scope-7"
        let peer = try Peer(tail)
        let preId = "00000000-0000-4000-8000-000000000001"
        let pre = try peer.message(preId, at: "2026-11-19T00:00:00.100Z", text: "fixture-before-external-join")
        let f = try fixture(rows: ids.map { row($0) }, groups: Array(ids.dropLast()))
        let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
        f.api.groupInfo = ["channel": row(tail)["channel"] ?? [:], "group_info": info.base64EncodedString(),
            "epoch": peer.group.epoch(), "hash": SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined(),
            "is_stale": false, "group_generation": 0, "external_join_prerequisite": ["reason": "active_member_recovery"]]
        f.api.onSubmission = { body in
            let commit = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            _ = try peer.group.processMessage(provider: peer.provider, msg: commit)
            try peer.group.saveState(provider: peer.provider)
        }
        f.api.holdSubmission = true; f.api.holdReceipt = true
        f.api.setEvents([pre], scope: tail)
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.submitReply != nil }
        let original = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: tail))
        let postId = "00000000-0000-4000-8000-000000000011"
        let post = try peer.message(postId, at: "2026-11-19T00:00:02Z", text: "fixture-during-submit")
        let body = try XCTUnwrap(f.api.submitted)
        let commit: [String: Any] = ["event_id": f.api.commitEventId, "created_at": "2026-11-19T00:00:01Z", "type": "protocol",
            "data": ["type": "external_commit", "epoch": body["epoch"] ?? 1, "group_generation": 0,
                "created_at": "2026-11-19T00:00:01Z", "commit": body["commit"] ?? "",
                "device_id": try XCTUnwrap(f.client.currentDeviceId), "user": ["id": user, "project_id": "project"]]]
        f.api.setEvents([pre, commit, post], scope: tail); try injectSocket(post, into: f)
        try injectProtocol(commit, cid: tail, into: f)
        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: tail).contains { $0.eventId == f.api.commitEventId }) == true }
        XCTAssertNil(try inbox.fetchCursor(accountId: user, scopeCid: tail), "WS receipt retention cannot advance the offline fetch cursor")
        XCTAssertTrue(f.api.synced.isEmpty)
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let stored = try XCTUnwrap(E2eeInboxEventDTO.load(accountId: self.user, scopeCid: tail, eventId: f.api.commitEventId, context: context))
            XCTAssertNil(stored.appliedAt, "A retained isolated candidate cannot let the canonical join commit be skipped as historical")
        }
        let opened = expectation(description: "Concurrent open awaits the original operation")
        f.repo.ensureE2eeReady(for: try ChannelId(cid: tail)) { state in XCTAssertEqual(state, .ready); opened.fulfill() }
        f.api.lock.lock(); let submitted = f.api.submitReply; f.api.submitReply = nil; f.api.lock.unlock(); submitted?()
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.receiptReply != nil }
        XCTAssertEqual(f.client.loadPendingGenerationJoin(cid: tail)?.externalJoinBody, original.externalJoinBody)
        XCTAssertEqual(f.api.externalJoins, 1)
        XCTAssertFalse(hasPlaintext(f, id: postId, text: "fixture-during-submit"))
        let reconcileId = "00000000-0000-4000-8000-000000000012"
        let duringReceipt = try peer.message(reconcileId, at: "2026-11-19T00:00:03Z", text: "fixture-during-receipt")
        f.api.setEvents([pre, commit, post, duringReceipt], scope: tail); try injectSocket(duringReceipt, into: f)
        XCTAssertTrue(f.api.synced.isEmpty, "Receipt reconciliation retains its original owner without realtime sync")
        XCTAssertFalse(hasPlaintext(f, id: reconcileId, text: "fixture-during-receipt"))
        f.api.lock.lock(); let receipt = f.api.receiptReply; f.api.receiptReply = nil; f.api.lock.unlock(); receipt?()
        wait(for: [opened], timeout: 8)
        awaitState(f) { self.hasPlaintext(f, id: postId, text: "fixture-during-submit") }
        awaitState(f) { self.hasPlaintext(f, id: reconcileId, text: "fixture-during-receipt") }
        XCTAssertEqual(f.api.externalJoins, 1)
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: tail))
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 8)
        XCTAssertNil(try inbox.localJoinReceiptProof(accountId: user, scopeCid: tail))
        XCTAssertEqual(try inbox.loadApplicationEvents(accountId: user, scopeCid: tail, disposition: .preJoinHistorical).map(\.eventId), [preId])
        XCTAssertFalse(hasPlaintext(f, id: preId, text: "fixture-before-external-join"))
        let activeId = "00000000-0000-4000-8000-000000000013"
        let active = try peer.message(activeId, at: "2026-11-19T00:00:04Z", text: "fixture-after-activation")
        f.api.setEvents([pre, commit, post, duringReceipt, active], scope: tail); try injectSocket(active, into: f)
        awaitState(f) { self.hasPlaintext(f, id: activeId, text: "fixture-after-activation") }
    }

    private func persistInvitationAccount(in f: Fixture) throws {
        let now = Date()
        let account = CurrentUserPayload(
            id: user, projectId: "project", name: "Invite recipient", imageURL: nil,
            phone: nil, email: nil, role: .user, createdAt: now, updatedAt: now,
            deactivatedAt: nil, lastActiveAt: now, isOnline: false, isInvisible: false,
            isBanned: false, isBlocked: false, language: nil, isEmailVerified: true,
            bellBoyId: "", aboutMe: ""
        )
        try f.db.writeAndWait { session in
            try session.saveCurrentUser(payload: account, projectId: "project")
        }
    }

    func testPendingWelcomeWaitsForConfirmedAccept() throws {
        let cid = "team:project:pending-consent", id = try ChannelId(cid: cid), peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        let welcomeAt = "2026-11-19T00:00:01Z"
        var welcome: [String: Any] = [:]
        let f = try fixture(rows: [], groups: [], prepare: { client in
            welcome = try peer.welcome(client, user: self.user, at: welcomeAt).0
        })
        let pending = try payload([row(cid, role: "pending")]).channels[0]
        try persistInvitationAccount(in: f)
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: pending, query: nil, cache: nil)
        }
        let inbox = E2eeDurableInboxStore(database: f.db)
        let welcomeId = try XCTUnwrap(welcome["event_id"] as? String)
        try injectProtocol(welcome, cid: cid, into: f)
        try injectProtocol(welcome, cid: cid, into: f)
        awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).map(\.eventId)) == [welcomeId] }
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        XCTAssertNil(try inbox.applyCursor(accountId: user, scopeCid: cid))
        XCTAssertTrue(f.api.synced.isEmpty)
        XCTAssertEqual(f.api.externalJoins, 0)

        let messageId = "00000000-0000-4000-8000-000000000003"
        let message = try peer.message(messageId, at: "2026-11-19T00:00:02Z", text: "requires acceptance")
        f.api.acceptedMembership = row(cid)
        f.api.setEvents([welcome, message], scope: cid)
        f.repo.loginTime = formatter.date(from: "2026-11-19T00:00:00Z")
        let signal = E2eeInviteAcceptedSignalEvent(cid: id, targetUserId: user, topicCids: [])
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: signal)
        awaitState(f) { f.repo.readiness(for: id) == .ready }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        XCTAssertEqual(try inbox.applyCursor(accountId: user, scopeCid: cid)?.eventId, messageId)
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: messageId, context: context)?.text, "requires acceptance")
        }
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testReconnectAfterPeerAcceptReplaysRetainedWelcome() throws {
        try assertReconnectAfterPeerAccept(retained: true)
    }

    func testReconnectAfterPeerAcceptFetchesMissedWelcomeBeforeExternalJoin() throws {
        try assertReconnectAfterPeerAccept(retained: false)
    }

    func testOwnerSecondaryDeviceFetchesWelcomeBeforeExternalJoinForNewE2eeChannel() throws {
        try assertSecondaryDeviceNewChannelFetchesWelcome(cid: "team:project:owner-secondary-welcome", role: "owner")
    }

    func testMessagingSecondaryDeviceFetchesWelcomeBeforeExternalJoinForNewE2eeChannel() throws {
        try assertSecondaryDeviceNewChannelFetchesWelcome(cid: "messaging:project:dm-secondary-welcome", role: "member")
    }

    func testOutOfOrderWebsocketCommitBeforeWelcomeDoesNotSkipPostWelcomeEpochProgression() throws {
        let cid = "team:project:ws-commit-before-welcome", id = try ChannelId(cid: cid), peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        let base = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let loginDate = base.addingTimeInterval(-30)
        let createdAt = formatter.string(from: base.addingTimeInterval(-20))
        let welcomeAt = formatter.string(from: base.addingTimeInterval(-20))
        let ep1MsgAt = formatter.string(from: base.addingTimeInterval(-15))
        let ep2CommitAt = formatter.string(from: base.addingTimeInterval(-10))
        let ep2MsgAt = formatter.string(from: base.addingTimeInterval(-5))
        var welcome: [String: Any] = [:]
        var joined = row(cid, role: "owner")
        var channel = try XCTUnwrap(joined["channel"] as? [String: Any])
        channel["created_at"] = createdAt; channel["updated_at"] = createdAt
        joined["channel"] = channel
        var membership = try XCTUnwrap(joined["membership"] as? [String: Any])
        membership["created_at"] = createdAt; membership["updated_at"] = createdAt
        joined["membership"] = membership
        let f = try fixture(rows: [joined], groups: [], prepare: { client in
            welcome = try peer.welcome(client, user: self.user, at: welcomeAt).0
        })
        try persistInvitationAccount(in: f)
        let ep1MsgId = "00000000-0000-4000-8000-000000000031"
        let ep1Msg = try peer.message(ep1MsgId, at: ep1MsgAt, text: "epoch-1 before ws commit")

        // Peer advances group to Epoch 2 (e.g. re-inviting another member).
        let extraProvider = Provider()
        let extraIdentity = try Identity(provider: extraProvider, userId: "extra-member")
        let addExtra = try peer.group.addMembers(provider: peer.provider, sender: peer.identity,
            newMembers: [try extraIdentity.keyPackage(provider: extraProvider)])
        try peer.group.mergePendingCommit(provider: peer.provider)
        try peer.group.saveState(provider: peer.provider)
        let ep2CommitId = "00000000-0000-4000-8000-000000000032"
        let ep2Commit: [String: Any] = ["event_id": ep2CommitId, "created_at": ep2CommitAt, "type": "protocol",
            "data": ["type": "commit", "epoch": peer.group.epoch(), "group_generation": 0,
                "user": ["id": "fixture-peer", "project_id": "project"], "created_at": ep2CommitAt,
                "commit": addExtra.commit.base64EncodedString()]]
        let ep2MsgId = "00000000-0000-4000-8000-000000000033"
        let ep2Msg = try peer.message(ep2MsgId, at: ep2MsgAt, text: "epoch-2 after ws commit")

        // Out-of-order realtime WebSocket delivers Epoch-2 Commit BEFORE initial sync fetches Epoch-1 Welcome!
        try injectProtocol(ep2Commit, cid: cid, into: f)
        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).contains { $0.eventId == ep2CommitId }) == true }
        XCTAssertNil(try inbox.applyCursor(accountId: user, scopeCid: cid),
            "Out-of-order WS commit on unfetched scope must NOT advance applyCursor before Welcome")

        // Now channel-list refresh fetches ordered history [Welcome ep=1, ep1Msg, ep2Commit, ep2Msg].
        f.api.setEvents([welcome, ep1Msg, ep2Commit, ep2Msg], scope: cid)
        f.api.syncPayload = { [api = f.api] body in
            guard let cursor = body.cursors[cid],
                  let after = DateFormatter.Ermis.rfc3339Date(from: cursor.createdAt) else {
                return ["channels": [:]]
            }
            let events = (api.events[cid] ?? []).filter { row in
                guard let raw = row["created_at"] as? String, let date = DateFormatter.Ermis.rfc3339Date(from: raw),
                      let eventId = row["event_id"] as? String else { return false }
                return date > after || (date == after && eventId > cursor.eventId)
            }
            let next = events.last.map { ["created_at": $0["created_at"], "event_id": $0["event_id"]] }
            return ["channels": [cid: ["events": events, "has_more": false, "next_cursor": next as Any? ?? NSNull()]]]
        }
        f.repo.loginTime = loginDate
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { [.ready, .failed, .needsRetry, .infrastructureRetryable].contains(f.repo.readiness(for: id)) }
        XCTAssertEqual(f.repo.readiness(for: id), .ready)
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 2,
            "Deferred WS Epoch-2 Commit must apply cleanly after Epoch-1 Welcome joins")
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: ep1MsgId, context: context)?.text, "epoch-1 before ws commit")
            XCTAssertEqual(MessageDecryptDTO.load(messageId: ep2MsgId, context: context)?.text, "epoch-2 after ws commit")
        }
    }

    private func assertSecondaryDeviceNewChannelFetchesWelcome(cid: String, role: String) throws {
        let id = try ChannelId(cid: cid), peer = try Peer(cid)
        let createdAt = "2026-11-19T00:00:10Z", welcomeAt = "2026-11-19T00:00:10Z", messageAt = "2026-11-19T00:00:12Z"
        var welcome: [String: Any] = [:]
        var joined = row(cid, role: role)
        var channel = try XCTUnwrap(joined["channel"] as? [String: Any])
        channel["created_at"] = createdAt
        channel["updated_at"] = createdAt
        joined["channel"] = channel
        var membership = try XCTUnwrap(joined["membership"] as? [String: Any])
        membership["created_at"] = createdAt
        membership["updated_at"] = createdAt
        joined["membership"] = membership
        let f = try fixture(rows: [joined], groups: [], prepare: { client in
            welcome = try peer.welcome(client, user: self.user, at: welcomeAt).0
        })
        try persistInvitationAccount(in: f)
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        let messageId = "00000000-0000-4000-8000-000000000021"
        let message = try peer.message(messageId, at: messageAt, text: "owner epoch-1 welcome plaintext")
        f.api.setEvents([welcome, message], scope: cid)
        f.api.syncPayload = { [api = f.api] body in
            guard let cursor = body.cursors[cid],
                  let after = DateFormatter.Ermis.rfc3339Date(from: cursor.createdAt) else {
                XCTFail("Expected a first sync cursor")
                return ["channels": [:]]
            }
            let events = (api.events[cid] ?? []).filter { row in
                guard let raw = row["created_at"] as? String, let date = DateFormatter.Ermis.rfc3339Date(from: raw),
                      let eventId = row["event_id"] as? String else { return false }
                return date > after || (date == after && eventId > cursor.eventId)
            }
            let next = events.last.map { ["created_at": $0["created_at"], "event_id": $0["event_id"]] }
            return ["channels": [cid: ["events": events, "has_more": false, "next_cursor": next as Any? ?? NSNull()]]]
        }
        // Device logged in before the other device created the E2EE channel (inviteAcceptedAt == nil, updated == created).
        f.repo.loginTime = ISO8601DateFormatter().date(from: "2026-11-19T00:00:00Z")
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { [.ready, .failed, .needsRetry, .infrastructureRetryable].contains(f.repo.readiness(for: id)) }
        XCTAssertEqual(f.repo.readiness(for: id), .ready)
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: messageId, context: context)?.text, "owner epoch-1 welcome plaintext")
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        XCTAssertEqual(f.api.externalJoins, 0, "Secondary device logged in before channel creation must join via Welcome, not external_commit")
    }

    private func assertReconnectAfterPeerAccept(retained: Bool) throws {
        let cid = "team:project:offline-peer-accept", id = try ChannelId(cid: cid), peer = try Peer(cid)
        let welcomeAt = "2026-11-19T00:00:01Z", messageAt = "2026-11-19T00:00:03Z"
        var welcome: [String: Any] = [:]
        var joined = row(cid)
        var membership = try XCTUnwrap(joined["membership"] as? [String: Any])
        membership["updated_at"] = "2026-11-19T00:00:02Z"
        joined["membership"] = membership
        let f = try fixture(rows: [joined], groups: [], prepare: { client in
            welcome = try peer.welcome(client, user: self.user, at: welcomeAt).0
        })
        try persistInvitationAccount(in: f)
        let inbox = E2eeDurableInboxStore(database: f.db)
        if retained {
            let pending = try payload([row(cid, role: "pending")]).channels[0]
            try f.db.writeAndWait { _ = try $0.saveChannel(payload: pending, query: nil, cache: nil) }
            try injectProtocol(welcome, cid: cid, into: f)
            awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).count) == 1 }
        }
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        XCTAssertNil(try inbox.applyCursor(accountId: user, scopeCid: cid))
        let sameTimeId = "00000000-0000-4000-8000-000000000001"
        let messageId = "00000000-0000-4000-8000-000000000003"
        let sameTime = try peer.message(sameTimeId, at: welcomeAt, text: "same timestamp as Welcome")
        let message = try peer.message(messageId, at: messageAt, text: "after peer accepted offline")
        f.api.setEvents([welcome, sameTime, message], scope: cid)
        let zeroId = "00000000-0000-0000-0000-000000000000"
        let expectedStart = retained ? welcomeAt : "2026-11-19T00:00:00Z"
        let expectedDate = try XCTUnwrap(DateFormatter.Ermis.rfc3339Date(from: expectedStart))
        f.api.syncPayload = { [api = f.api] body in
            guard let cursor = body.cursors[cid],
                  let after = DateFormatter.Ermis.rfc3339Date(from: cursor.createdAt) else {
                XCTFail("Expected a first sync cursor")
                return ["channels": [:]]
            }
            if api.synced.count == 1 {
                XCTAssertEqual(after, expectedDate)
                XCTAssertEqual(cursor.eventId, zeroId)
            }
            let events = (api.events[cid] ?? []).filter { row in
                guard let raw = row["created_at"] as? String, let date = DateFormatter.Ermis.rfc3339Date(from: raw),
                      let eventId = row["event_id"] as? String else { return false }
                return date > after || (date == after && eventId > cursor.eventId)
            }
            let next = events.last.map { ["created_at": $0["created_at"], "event_id": $0["event_id"]] }
            return ["channels": [cid: ["events": events, "has_more": false, "next_cursor": next as Any? ?? NSNull()]]]
        }
        f.repo.loginTime = ISO8601DateFormatter().date(from: "2026-11-19T00:00:00Z")
        // Only the normal channel-list refresh is delivered. There is no accept websocket event.
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { [.ready, .failed, .needsRetry, .infrastructureRetryable].contains(f.repo.readiness(for: id)) }
        XCTAssertEqual(f.repo.readiness(for: id), .ready)
        XCTAssertEqual(try inbox.applyCursor(accountId: user, scopeCid: cid)?.eventId, messageId)
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: sameTimeId, context: context)?.text, "same timestamp as Welcome")
            XCTAssertEqual(MessageDecryptDTO.load(messageId: messageId, context: context)?.text, "after peer accepted offline")
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testDeclineDropsPendingWelcomeAndNewInvitationCanJoin() throws {
        let cid = "team:project:declined-consent", id = try ChannelId(cid: cid), peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        var first: [String: Any] = [:]
        var nextKeyPackage: KeyPackage?
        let f = try fixture(rows: [], groups: [], prepare: { client in
            first = try peer.welcome(client, user: self.user, at: "2026-11-19T00:00:01Z").0
            nextKeyPackage = try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
        })
        let pending = try payload([row(cid, role: "pending")]).channels[0]
        try persistInvitationAccount(in: f)
        var reject: NotificationInviteRespondBackEvent?
        try f.db.writeAndWait { session in
            let channel = try session.saveChannel(payload: pending, query: nil, cache: nil)
            let member = try XCTUnwrap(channel.membership)
            reject = try NotificationInviteRespondBackEvent(topicCids: [], channel: channel.asModel(),
                mlsEnabled: true, member: member.asModel(), respondBackType: .reject,
                createdAt: XCTUnwrap(formatter.date(from: "2026-11-19T00:00:02Z")))
        }
        let inbox = E2eeDurableInboxStore(database: f.db)
        try injectProtocol(first, cid: cid, into: f)
        awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).count) == 1 }
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: try XCTUnwrap(reject))
        awaitState(f) { (try? inbox.loadPendingEvents(accountId: self.user, scopeCid: cid).isEmpty) == true }
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        XCTAssertNil(try inbox.applyCursor(accountId: user, scopeCid: cid))
        let oldLeaves = peer.group.membersByUserId(userId: user).map(\.index)
        _ = try peer.group.removeMembers(provider: peer.provider, sender: peer.identity, memberIndices: oldLeaves)
        try peer.group.mergePendingCommit(provider: peer.provider)
        var (newWelcome, _, _) = try peer.welcome(f.client, user: user, at: "2026-11-19T00:00:03Z",
                                                   keyPackage: XCTUnwrap(nextKeyPackage))
        newWelcome["event_id"] = "00000000-0000-4000-8000-000000000004"
        var accepted = row(cid)
        var membership = try XCTUnwrap(accepted["membership"] as? [String: Any])
        membership["created_at"] = "2026-11-19T00:00:03Z"
        accepted["membership"] = membership
        f.api.acceptedMembership = accepted
        f.api.setEvents([newWelcome], scope: cid)
        // A delayed duplicate of the declined Welcome can arrive before the accepted scope refresh.
        try injectProtocol(first, cid: cid, into: f)
        f.repo.loginTime = formatter.date(from: "2026-11-19T00:00:00Z")
        f.repo.reconcileAcceptedMembership(in: id)
        awaitState(f) { f.repo.readiness(for: id) == .ready }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 3)
        XCTAssertEqual(try inbox.applyCursor(accountId: user, scopeCid: cid)?.eventId, newWelcome["event_id"] as? String)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testAcceptedInvitationFetchesWelcomeBeforeJoiningAndDecryptsExistingHistory() throws {
        let cid = "team:project:accepted-invitation", peer = try Peer(cid)
        let base = Date().addingTimeInterval(60), formatter = ISO8601DateFormatter()
        let times = (0...2).map { formatter.string(from: base.addingTimeInterval(Double($0))) }
        let id = try ChannelId(cid: cid)
        var welcome: [String: Any] = [:]
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            welcome = try peer.welcome(client, user: self.user, at: times[1]).0
        })
        let first = "00000000-0000-4000-8000-000000000003"
        let message = try peer.message(first, at: times[2], text: "fixture-before-accept")
        try persistInvitationAccount(in: f)
        f.api.acceptedMembership = row(cid)
        f.api.setEvents([welcome, message], scope: cid)
        f.repo.loginTime = formatter.date(from: "2026-11-18T00:00:00Z")
        let invitationDate = formatter.date(from: "2026-11-19T00:00:00Z")
        f.api.onScopeSync = { body in
            XCTAssertEqual(body.cursors[cid].flatMap { DateFormatter.Ermis.rfc3339Date(from: $0.createdAt) }, invitationDate)
        }
        f.api.holdSyncScope = cid
        f.repo.reconcileAcceptedMembership(in: id)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        f.api.lock.lock()
        let syncReply = f.api.syncReply; f.api.syncReply = nil; f.api.holdSyncScope = nil
        f.api.lock.unlock()
        try XCTUnwrap(syncReply)()
        awaitState(f) { f.repo.readiness(for: id) == .ready }
        let historyMessage = try XCTUnwrap(message["data"] as? [String: Any])
        let cipher = try XCTUnwrap((historyMessage["mls_ciphertext"] as? String).flatMap { Data(base64Encoded: $0) })
        var historyRow = row(cid)
        historyRow["messages"] = [historyMessage]
        let history = try payload([historyRow])
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let cached = try XCTUnwrap(MessageDecryptDTO.load(messageId: first, context: context))
            XCTAssertEqual(cached.text, "fixture-before-accept")
            XCTAssertEqual(cached.ciphertextHash, Data(SHA256.hash(data: cipher)))
            // The scope sync caches plaintext. A regular page materializes its timeline row.
            _ = try session.saveChannel(payload: history.channels[0], query: nil, cache: nil)
            let displayed = try XCTUnwrap(session.message(id: first))
            XCTAssertEqual(try displayed.asModel().text, "fixture-before-accept")
        }
        let inbox = E2eeDurableInboxStore(database: f.db)
        XCTAssertEqual(try inbox.applyCursor(accountId: user, scopeCid: cid)?.eventId, first)
        XCTAssertEqual(try inbox.loadApplicationEvents(accountId: user, scopeCid: cid, disposition: .decrypted).map(\.eventId), [first])
        XCTAssertEqual(f.repo.readiness(for: id), .ready)
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertEqual(f.api.synced, [Set([cid])], "Welcome delivery covers the normal bootstrap catch-up")
    }

    func testAcceptedReinviteRestoresLegacyWelcomeWithoutExternalJoin() throws {
        let cid = "team:project:legacy-reinvite", peer = try Peer(cid)
        let id = try ChannelId(cid: cid)
        let base = Date().addingTimeInterval(60), formatter = ISO8601DateFormatter()
        let times = (0...2).map { formatter.string(from: base.addingTimeInterval(Double($0))) }
        let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
        _ = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
        try peer.group.mergePendingCommit(provider: peer.provider)
        let oldId = "00000000-0000-4000-8000-000000000001"
        let oldMessage = try peer.message(oldId, at: times[0], text: "while removed")
        var welcome: [String: Any] = [:]
        var socketKeyPackage: KeyPackage?
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let isolated = try client.externalJoinIsolated(cid: cid, generation: 0, groupInfo: info,
                                                          expectedGroupId: peer.group.groupId())
            let marker = try XCTUnwrap(client.loadPendingGenerationJoin(cid: cid))
            try client.activateExternalJoinCandidate(cid: cid, expected: marker, group: isolated.group)
            try client.finishExternalJoinCandidate(cid: cid, expected: marker)
            try client.deleteGroup(cid: cid)
            welcome = try peer.welcome(client, user: self.user, at: times[1]).0
            socketKeyPackage = try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
        })
        let first = "00000000-0000-4000-8000-000000000003"
        let message = try peer.message(first, at: times[2], text: "after reinvite")
        try persistInvitationAccount(in: f)
        f.api.acceptedMembership = row(cid)
        f.api.setEvents([oldMessage, welcome, message], scope: cid)
        f.repo.loginTime = formatter.date(from: "2026-11-18T00:00:00Z")

        f.repo.reconcileAcceptedMembership(in: id)
        awaitState(f) { f.repo.readiness(for: id) == .ready }
        let historyMessage = try XCTUnwrap(message["data"] as? [String: Any])
        let ciphertext = try XCTUnwrap((historyMessage["mls_ciphertext"] as? String).flatMap { Data(base64Encoded: $0) })
        var historyRow = row(cid)
        historyRow["messages"] = [historyMessage]
        let history = try payload([historyRow])
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let cached = try XCTUnwrap(MessageDecryptDTO.load(messageId: first, context: context))
            XCTAssertEqual(cached.text, "after reinvite")
            XCTAssertEqual(cached.ciphertextHash, Data(SHA256.hash(data: ciphertext)))
            XCTAssertNil(MessageDecryptDTO.load(messageId: oldId, context: context))
            _ = try session.saveChannel(payload: history.channels[0], query: nil, cache: nil)
            XCTAssertEqual(try XCTUnwrap(session.message(id: first)).asModel().text, "after reinvite")
        }
        let inbox = E2eeDurableInboxStore(database: f.db)
        XCTAssertEqual(try inbox.applyCursor(accountId: user, scopeCid: cid)?.eventId, first)
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        XCTAssertNil(f.client.loadGenerationMarker(cid: cid)?.providerPath)

        let localLeaves = peer.group.membersByUserId(userId: user).map(\.index)
        XCTAssertFalse(localLeaves.isEmpty)
        _ = try peer.group.removeMembers(provider: peer.provider, sender: peer.identity, memberIndices: localLeaves)
        try peer.group.mergePendingCommit(provider: peer.provider)
        try f.repo.deleteGroup(cid: cid)
        let secondWelcomeTime = formatter.string(from: base.addingTimeInterval(3))
        let (secondWelcome, _, _) = try peer.welcome(f.client, user: user, at: secondWelcomeTime,
                                                     keyPackage: XCTUnwrap(socketKeyPackage))
        try injectProtocol(secondWelcome, cid: cid, into: f)
        try injectProtocol(secondWelcome, cid: cid, into: f)
        awaitState(f) { f.client.isGroupLoaded(cid: cid) }
        let realtimeID = "00000000-0000-4000-8000-000000000005"
        let realtime = try peer.message(realtimeID, at: formatter.string(from: base.addingTimeInterval(4)),
                                        text: "after socket reinvite")
        try injectSocket(realtime, into: f)
        awaitState(f) { self.hasPlaintext(f, id: realtimeID, text: "after socket reinvite") }
        try f.db.writeAndWait { session in
            XCTAssertEqual(session.channel(cid: id)?.mlsFirstDecryptableEpoch?.uint64Value, peer.group.epoch())
        }
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testH4OwnDeclineRetiresInstalledWelcomeWithoutFetching() throws {
        let cid = "team:project:own-decline", id = try ChannelId(cid: cid), peer = try Peer(cid)
        let f = try fixture(rows: [row(cid, role: "pending")], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: ISO8601DateFormatter().string(from: Date()))
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        let channel = try payload([row(cid, role: "pending")]).channels[0]
        try persistInvitationAccount(in: f)
        var reject: NotificationInviteRespondBackEvent?
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = Date().addingTimeInterval(-30).bridgeDate
            let member = try XCTUnwrap(dto.membership)
            reject = try NotificationInviteRespondBackEvent(topicCids: [], channel: dto.asModel(),
                mlsEnabled: true, member: member.asModel(), respondBackType: .reject, createdAt: Date())
        }
        XCTAssertTrue(f.client.isGroupLoaded(cid: id.rawValue))
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: try XCTUnwrap(reject))
        awaitState(f) { !f.client.isGroupLoaded(cid: id.rawValue) }
        XCTAssertTrue(f.api.synced.isEmpty)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testH5OfflineKickRetiresOldGroupBeforeApplyingSamePageWelcome() throws {
        try assertOfflineKickRetiresOldGroup(multipleRemovalPages: false)
    }

    func testH5LaterRemovalPageRetiresOldGroupBeforeScopeReplay() throws {
        try assertOfflineKickRetiresOldGroup(multipleRemovalPages: true)
    }

    private func assertOfflineKickRetiresOldGroup(multipleRemovalPages: Bool) throws {
        let cid = "team:project:offline-kick", id = try ChannelId(cid: cid), peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        let stamps = (0...3).map { formatter.string(from: Date().addingTimeInterval(Double($0) - 120)) }
        var newWelcome: [String: Any] = [:]
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, first, tree) = try peer.welcome(client, user: self.user, at: stamps[0])
            _ = try client.joinWithWelcome(cid: cid, welcome: first, ratchetTree: tree, expectedEpoch: 1)
            let leaves = peer.group.membersByUserId(userId: self.user).map(\.index)
            _ = try peer.group.removeMembers(provider: peer.provider, sender: peer.identity, memberIndices: leaves)
            try peer.group.mergePendingCommit(provider: peer.provider)
            newWelcome = try peer.welcome(client, user: self.user, at: stamps[2]).0
        })
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        var membershipRow = row(cid)
        var membership = try XCTUnwrap(membershipRow["membership"] as? [String: Any])
        membership["created_at"] = stamps[2]
        membershipRow["membership"] = membership
        let channel = try payload([membershipRow]).channels[0]
        try persistInvitationAccount(in: f)
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = formatter.date(from: stamps[0])?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let messageId = "00000000-0000-4000-8000-000000000003"
        let message = try peer.message(messageId, at: stamps[3], text: "after offline re-invite")
        f.api.setEvents([newWelcome, message], scope: cid)
        let removalId = "00000000-0000-4000-8000-000000000004"
        let removed: [String: Any] = ["events": [["event_id": removalId, "cid": cid, "removed_at": stamps[1],
            "removal_type": "kicked", "self_remove": false]], "has_more": false,
            "next_cursor": ["event_id": removalId, "removed_at": stamps[1]]]
        let earlierId = "00000000-0000-4000-8000-000000000001"
        f.api.syncPayload = { [api = f.api] body in
            let channels: [String: Any] = body.cursors[cid] == nil ? [:] : [cid: ["events": api.events[cid] ?? [],
                "has_more": false, "next_cursor": ["event_id": messageId, "created_at": stamps[3]]]]
            switch body.removedCursor?.eventId {
            case nil where multipleRemovalPages:
                return ["channels": channels, "removed_channels": ["events": [["event_id": earlierId,
                    "cid": "team:project:unrelated-removal", "removed_at": stamps[0], "removal_type": "kicked",
                    "self_remove": false]], "has_more": true,
                    "next_cursor": ["event_id": earlierId, "removed_at": stamps[0]]]]
            case .some(let id) where id == earlierId:
                XCTAssertTrue(body.cursors.isEmpty)
                return ["channels": channels, "removed_channels": removed]
            case .some(let id) where id == removalId:
                return ["channels": channels]
            default:
                return ["channels": channels, "removed_channels": removed]
            }
        }
        f.repo.loginTime = formatter.date(from: stamps[0])
        let inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.performE2eChannelSync(cid: id)
        awaitState(f) {
            (try? inbox.removedCursor(accountId: self.user)?.eventId) == removalId
                && (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == messageId
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        XCTAssertEqual(f.api.externalJoins, 0)
        if multipleRemovalPages { XCTAssertEqual(Array(f.api.synced.prefix(3)), [[cid], [], [cid]]) }
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(session.channel(cid: id)?.membership?.user.userId, self.user)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: messageId, context: context)?.text, "after offline re-invite")
        }
        XCTAssertEqual(try inbox.removedCursor(accountId: user)?.eventId, removalId)
        XCTAssertEqual(try inbox.applyCursor(accountId: user, scopeCid: cid)?.eventId, messageId)
    }

    private func k11LegacyRemoval(_ client: MlsClient, peer: Peer, cid: String) throws {
        let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
        let join = try client.externalJoinIsolated(cid: cid, generation: 0, groupInfo: info,
                                                  expectedGroupId: peer.group.groupId())
        let candidate = try XCTUnwrap(client.loadPendingGenerationJoin(cid: cid))
        try client.activateExternalJoinCandidate(cid: cid, expected: candidate, group: join.group)
        try client.finishExternalJoinCandidate(cid: cid, expected: candidate)
        let old = try XCTUnwrap(client.loadGenerationMarker(cid: cid))
        XCTAssertNotNil(old.providerPath)
        try client.deleteGroup(cid: cid)
        try client.saveGenerationMarker(old) // Model data upgraded from a release with the stale marker.
        XCTAssertFalse(client.isGroupLoaded(cid: cid))
        _ = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
        try peer.group.mergePendingCommit(provider: peer.provider)
    }

    func testK11ValidWelcomeSurvivesPeerRotationDuringAccept() throws {
        let cid = "team:project:k11-valid", peer = try Peer(cid), id = try ChannelId(cid: cid)
        let formatter = ISO8601DateFormatter(), base = Date().addingTimeInterval(65)
        let stamps = (0...3).map { formatter.string(from: base.addingTimeInterval(Double($0))) }
        var welcome: [String: Any] = [:]
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            try self.k11LegacyRemoval(client, peer: peer, cid: cid)
            welcome = try peer.welcome(client, user: self.user, at: stamps[0]).0
        })
        let firstID = "00000000-0000-4000-8000-000000000003"
        let first = try peer.message(firstID, at: stamps[1], text: "fixture-welcome-epoch")
        let nextID = "00000000-0000-4000-8000-000000000005"
        var rotated = false
        f.api.onScopeSync = { _ in
            guard !rotated else { return }
            rotated = true
            do {
                let change = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
                try peer.group.mergePendingCommit(provider: peer.provider)
                let commit: [String: Any] = ["event_id": "00000000-0000-4000-8000-000000000004",
                    "created_at": stamps[2], "type": "protocol", "data": ["type": "commit",
                    "epoch": peer.group.epoch(), "group_generation": 0, "device_id": "peer-device",
                    "commit": change.commit.base64EncodedString(), "user": ["id": "fixture-peer", "project_id": "project"]]]
                let next = try peer.message(nextID, at: stamps[3], text: "fixture-successor-epoch")
                f.api.setEvents([welcome, first, commit, next], scope: cid)
            } catch { XCTFail("Failed to rotate peer epoch: \(error)") }
        }
        try persistInvitationAccount(in: f)
        f.api.acceptedMembership = row(cid)
        f.repo.loginTime = formatter.date(from: "2026-11-18T00:00:00Z")
        f.repo.reconcileAcceptedMembership(in: id)
        awaitState(f) { f.repo.readiness(for: id) == .ready }
        XCTAssertTrue(rotated)
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 3)
        XCTAssertNil(f.client.loadGenerationMarker(cid: cid)?.providerPath)
        let inbox = E2eeDurableInboxStore(database: f.db)
        XCTAssertEqual(try inbox.loadApplicationEvents(accountId: user, scopeCid: cid, disposition: .decrypted).map(\.eventId), [firstID, nextID])
        f.api.lock.lock()
        let timeline = f.api.events[cid] ?? []
        f.api.lock.unlock()
        var history = row(cid)
        history["messages"] = timeline.filter { $0["type"] as? String == "application" }.compactMap { $0["data"] }
        let page = try payload([history])
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: firstID, context: context)?.text, "fixture-welcome-epoch")
            XCTAssertEqual(MessageDecryptDTO.load(messageId: nextID, context: context)?.text, "fixture-successor-epoch")
            _ = try session.saveChannel(payload: page.channels[0], query: nil, cache: nil)
            XCTAssertEqual(try XCTUnwrap(session.message(id: firstID)).asModel().text, "fixture-welcome-epoch")
            XCTAssertEqual(try XCTUnwrap(session.message(id: nextID)).asModel().text, "fixture-successor-epoch")
        }
    }

    func testK11CorrelatedConflictAutomaticallyRefetchesAndReachesReady() throws {
        try runK11ExternalJoin(.success)
    }

    func testK11Bare400PreservesExactCandidateAndDoesNotRefetch() throws {
        try runK11ExternalJoin(.unknown)
    }

    func testK11SecondHeadConflictStopsWithoutThirdOperation() throws {
        try runK11ExternalJoin(.conflictAgain)
    }

    func testK11UnchangedHeadCannotSubmitAnotherOperation() throws {
        try runK11ExternalJoin(.unchangedHead)
    }

    func testK11ForgedHeadEpochCannotSubmitAnotherOperation() throws {
        try runK11ExternalJoin(.inconsistentHead)
    }

    func testK11MismatchedConflictReceiptRetainsTheCandidate() throws {
        try runK11ExternalJoin(.mismatchedReceipt)
    }

    func testK11WelcomeArrivingDuringRefreshWins() throws {
        try runK11ExternalJoin(.welcomeWins)
    }

    func testK11MembershipLostDuringRefreshPreventsResubmit() throws {
        try runK11ExternalJoin(.membershipLost)
    }

    private enum K11Outcome: Equatable {
        case success, unknown, conflictAgain, unchangedHead, inconsistentHead, mismatchedReceipt, welcomeWins, membershipLost
    }

    private func runK11ExternalJoin(_ outcome: K11Outcome) throws {
        let cid = "team:project:k11-fallback", peer = try Peer(cid), id = try ChannelId(cid: cid)
        let formatter = ISO8601DateFormatter(), base = Date().addingTimeInterval(60)
        let stamps = (0...3).map { formatter.string(from: base.addingTimeInterval(Double($0))) }
        var welcome: [String: Any] = [:]
        var localKeyPackage: KeyPackage?
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            try self.k11LegacyRemoval(client, peer: peer, cid: cid)
            let otherProvider = Provider()
            let recipient = try Identity(provider: otherProvider, userId: self.user)
            let otherKeyPackage = try recipient.keyPackage(provider: otherProvider)
            // The server relayed the user's Welcome to this installation. The private KeyPackage belongs to another.
            welcome = try peer.welcome(client, user: self.user, at: stamps[0], keyPackage: otherKeyPackage).0
            if outcome == .welcomeWins {
                localKeyPackage = try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
            }
        })
        try persistInvitationAccount(in: f)
        f.api.acceptedMembership = row(cid)
        f.api.setEvents([welcome], scope: cid)
        f.repo.loginTime = formatter.date(from: "2026-11-18T00:00:00Z")
        var posts: [[String: Any]] = []
        let unknownReceipt = outcome == .unknown || outcome == .mismatchedReceipt
        f.api.holdK11Refresh = outcome == .welcomeWins || outcome == .membershipLost
        let initialHead = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
        let expectedFirstTarget = peer.group.epoch() + 1
        f.api.onK11Head = {
            let head = try outcome == .unchangedHead || outcome == .inconsistentHead ? initialHead
                : peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
            let epoch = outcome == .unchangedHead ? expectedFirstTarget - 1 : peer.group.epoch()
            return ["channel": self.row(cid)["channel"] ?? [:], "group_info": head.base64EncodedString(),
                "epoch": epoch, "hash": SHA256.hash(data: head).map { String(format: "%02x", $0) }.joined(),
                "is_stale": false, "group_generation": 0, "external_join_prerequisite": ["reason": "active_member_recovery"]]
        }
        f.api.onK11Post = { body, ordinal in
            posts.append(body)
            if ordinal == 1 {
                XCTAssertEqual((body["epoch"] as? NSNumber)?.uint64Value, expectedFirstTarget)
                // The peer merges a real commit after the SDK read GroupInfo and before the server admits the POST.
                _ = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
                try peer.group.mergePendingCommit(provider: peer.provider)
                XCTAssertEqual(peer.group.epoch(), expectedFirstTarget)
            }
            if ordinal == 1 || unknownReceipt || outcome == .conflictAgain {
                if ordinal == 2, outcome == .conflictAgain {
                    XCTAssertEqual((body["epoch"] as? NSNumber)?.uint64Value, peer.group.epoch() + 1)
                    _ = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
                    try peer.group.mergePendingCommit(provider: peer.provider)
                }
                return ErmisApiError(type: .inputNotCorrect, statusCode: 400, message: outcome == .unknown
                    ? "epoch_stale: fixture response without receipt" : "external join operation rejected: head_conflict")
            }
            XCTAssertEqual((body["epoch"] as? NSNumber)?.uint64Value, peer.group.epoch() + 1)
            let bytes = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            _ = try peer.group.processMessage(provider: peer.provider, msg: bytes)
            let joined: [String: Any] = ["event_id": f.api.commitEventId, "created_at": stamps[2], "type": "protocol",
                "data": ["type": "external_commit", "group_generation": 0, "epoch": peer.group.epoch(),
                         "commit": bytes.base64EncodedString(), "device_id": try XCTUnwrap(f.client.currentDeviceId),
                         "user": ["id": self.user, "project_id": "project"]]]
            let post = try peer.message("00000000-0000-4000-8000-000000000011", at: stamps[3], text: "fixture-after-explicit-retry")
            f.api.setEvents([welcome, joined, post], scope: cid)
            // The SDK accepts only the canonical receipt, even if the transport outcome was transient.
            return URLError(.timedOut)
        }
        f.api.onK11Receipt = { operation, last in
            let unknown = ["version": 1, "cid": cid, "operation_id": operation, "state": "outcome_unknown"] as [String: Any]
            guard outcome != .unknown, let last, operation == last["operation_id"] as? String,
                  let bytes = (last["commit"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  let gi = (last["group_info"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return unknown }
            let digest: (Data) -> String = { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
            var result = unknown
            result["epoch"] = last["epoch"]
            result["group_generation"] = 0
            result["commit_sha256"] = outcome == .mismatchedReceipt ? String(repeating: "0", count: 64) : digest(bytes)
            result["group_info_sha256"] = digest(gi)
            if posts.count == 1 || outcome == .conflictAgain || outcome == .mismatchedReceipt {
                result["state"] = "rejected"
                result["rejection_reason"] = "head_conflict"
                result["rejected_at"] = stamps[1]
            } else {
                result["state"] = "accepted"
                result["event_id"] = f.api.commitEventId
            }
            return result
        }
        f.repo.reconcileAcceptedMembership(in: id)
        if outcome == .welcomeWins || outcome == .membershipLost {
            awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.k11HeadReply != nil }
            if outcome == .welcomeWins {
                let admitted = try peer.welcome(f.client, user: user, at: stamps[2], keyPackage: XCTUnwrap(localKeyPackage)).0
                var newWelcome = admitted
                newWelcome["event_id"] = "00000000-0000-4000-8000-000000000012"
                let post = try peer.message("00000000-0000-4000-8000-000000000013", at: stamps[3], text: "fixture-after-welcome")
                f.api.setEvents([welcome, newWelcome, post], scope: cid)
                try injectProtocol(newWelcome, cid: cid, into: f)
                awaitState(f) { f.client.isGroupLoaded(cid: cid) }
            } else {
                try f.db.writeAndWait { session in
                    let channel = try XCTUnwrap(session.channel(cid: id))
                    channel.membership = nil
                }
            }
            f.api.lock.lock(); let reply = f.api.k11HeadReply; f.api.k11HeadReply = nil; f.api.lock.unlock()
            try XCTUnwrap(reply)()
        }
        let original: MlsClient.GroupGenerationMarker?
        if outcome == .success || outcome == .welcomeWins {
            awaitState(f) { f.repo.readiness(for: id) == .ready }
            original = nil
        } else {
            awaitState(f) { f.repo.readiness(for: id) == .failed }
            original = f.client.loadPendingGenerationJoin(cid: cid)
        }
        let inbox = E2eeDurableInboxStore(database: f.db)
        if unknownReceipt {
            XCTAssertEqual(f.api.k11HeadReads, 1)
            XCTAssertEqual(f.api.externalJoins, 1)
            XCTAssertNotNil(original)
            XCTAssertNotNil(try inbox.localJoinReceiptProof(accountId: user, scopeCid: cid))
            let retried = expectation(description: "Explicit retry reconciles the original operation")
            f.repo.ensureE2eeReady(for: id) { state in
                XCTAssertEqual(state, .failed)
                retried.fulfill()
            }
            wait(for: [retried], timeout: 8)
        }
        let submittedSuccessor = outcome == .success || outcome == .conflictAgain
        XCTAssertEqual(f.api.externalJoins, submittedSuccessor || outcome == .unknown ? 2 : 1)
        let first = try XCTUnwrap(posts.first)
        let second = try XCTUnwrap(posts.last)
        if outcome == .success {
            XCTAssertEqual(f.api.k11HeadReads, 2)
            XCTAssertNotEqual(first["operation_id"] as? String, second["operation_id"] as? String)
            XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
            XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cid))
            try f.db.writeAndWait { session in
                let context = try XCTUnwrap(session as? NSManagedObjectContext)
                XCTAssertEqual(MessageDecryptDTO.load(messageId: "00000000-0000-4000-8000-000000000011", context: context)?.text,
                               "fixture-after-explicit-retry")
            }
        } else if unknownReceipt {
            XCTAssertEqual(f.api.k11HeadReads, 1)
            XCTAssertEqual(first["operation_id"] as? String, second["operation_id"] as? String)
            XCTAssertEqual(first["commit"] as? String, second["commit"] as? String)
            XCTAssertEqual(first["group_info"] as? String, second["group_info"] as? String)
            XCTAssertEqual(original?.externalJoinBody, f.client.loadPendingGenerationJoin(cid: cid)?.externalJoinBody)
        } else {
            XCTAssertEqual(f.api.k11HeadReads, 2)
            XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cid))
            XCTAssertNil(try inbox.localJoinReceiptProof(accountId: user, scopeCid: cid))
            if outcome == .conflictAgain {
                XCTAssertNotEqual(first["operation_id"] as? String, second["operation_id"] as? String)
                XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
            }
            if outcome == .welcomeWins {
                XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
                try f.db.writeAndWait { session in
                    let context = try XCTUnwrap(session as? NSManagedObjectContext)
                    XCTAssertEqual(MessageDecryptDTO.load(messageId: "00000000-0000-4000-8000-000000000013", context: context)?.text,
                                   "fixture-after-welcome")
                }
            }
        }
    }

    func testRealtimeRemovalDiscardsPreparedLegacyWelcome() throws {
        let cid = "team:project:remove-prepared-welcome"
        let channelID = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
            let candidate = try client.externalJoinIsolated(cid: cid, generation: 0, groupInfo: info,
                                                           expectedGroupId: peer.group.groupId())
            let pending = try XCTUnwrap(client.loadPendingGenerationJoin(cid: cid))
            try client.activateExternalJoinCandidate(cid: cid, expected: pending, group: candidate.group)
            try client.finishExternalJoinCandidate(cid: cid, expected: pending)
            try client.deleteGroup(cid: cid)
            _ = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
            try peer.group.mergePendingCommit(provider: peer.provider)
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: ISO8601DateFormatter().string(from: Date()))
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: peer.group.epoch())
        })
        try persistInvitationAccount(in: f)
        XCTAssertTrue(try f.client.hasPreparedLegacyWelcome(cid: cid))
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        var member: ChatUser?
        try f.db.writeAndWait { session in
            member = try session.user(id: self.user, projectId: "project")?.asModel()
        }
        let removal = MemberRemovedEvent(member: try XCTUnwrap(member), isSelfLeave: false, cid: channelID,
                                         parentCid: nil, topicCids: [], createdAt: Date())
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: removal)
        XCTAssertFalse(try f.client.hasPreparedLegacyWelcome(cid: cid))
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        XCTAssertThrowsError(try Group.loadFromStorage(provider: XCTUnwrap(f.client.provider), cid: cid))
    }

    func testRealtimeCiphertextSurvivesChannelMetadataProjectionBeforeDecrypt() throws {
        let cid = "team:project:realtime-projection"
        let channelId = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        let base = Date().addingTimeInterval(60)
        let welcomeTime = formatter.string(from: base)
        let messageTime = formatter.string(from: base.addingTimeInterval(1))
        var welcome: [String: Any] = [:]
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            welcome = try peer.welcome(client, user: self.user, at: welcomeTime).0
        })
        try persistInvitationAccount(in: f)
        f.api.acceptedMembership = row(cid)
        f.api.setEvents([welcome], scope: cid)
        f.repo.loginTime = formatter.date(from: "2026-11-18T00:00:00Z")
        f.repo.reconcileAcceptedMembership(in: channelId)
        awaitState(f) { f.repo.readiness(for: channelId) == .ready }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        let syncsBeforeDelivery = f.api.synced
        XCTAssertEqual(syncsBeforeDelivery, [Set([cid])])

        let uuid = "00000000-0000-4000-8000-000000000006"
        let envelope = try peer.message(uuid, at: messageTime, text: "fixture-first-realtime")
        let message = try XCTUnwrap(envelope["data"] as? [String: Any])
        let ciphertext = try XCTUnwrap((message["mls_ciphertext"] as? String).flatMap { Data(base64Encoded: $0) })
        var preview = message
        preview.removeValue(forKey: "mls_ciphertext")
        preview.removeValue(forKey: "mls_epoch")
        preview.removeValue(forKey: "group_generation")
        preview.removeValue(forKey: "content_type")
        let eventUser = try XCTUnwrap(message["user"])
        let channel = try XCTUnwrap(row(cid)["channel"])
        func decode(_ type: String, message: [String: Any]) throws -> Event {
            let bytes = try JSONSerialization.data(withJSONObject: [
                "type": type, "cid": cid, "channel": channel, "user": eventUser,
                "created_at": messageTime, "message": message,
            ])
            return try EventDecoder().decode(from: bytes)
        }
        // Both events are materialized before the posting queue lets MLS read the committed row.
        let newMessage = try decode("message.new", message: message)
        let metadataUpdate = try decode("channel.updated", message: preview)
        let posted = expectation(description: "Realtime and metadata events committed together")
        f.center.process([newMessage, metadataUpdate]) { posted.fulfill() }
        wait(for: [posted], timeout: 5)

        try f.db.writeAndWait { session in
            let stored = try XCTUnwrap(session.message(id: uuid))
            XCTAssertEqual(stored.encryptedData, ciphertext)
            XCTAssertEqual(stored.mlsEpoch, 1)
        }
        awaitState(f) { self.hasPlaintext(f, id: uuid, text: "fixture-first-realtime") }
        try f.db.writeAndWait { session in
            let stored = try XCTUnwrap(session.message(id: uuid))
            XCTAssertEqual(stored.decryptedMessage?.ciphertextHash, Data(SHA256.hash(data: ciphertext)))
            XCTAssertEqual(try stored.asModel().text, "fixture-first-realtime")
        }

        let nextId = "00000000-0000-4000-8000-000000000007"
        let next = try peer.message(nextId, at: formatter.string(from: base.addingTimeInterval(2)), text: "fixture-next-realtime")
        try injectSocket(next, into: f)
        awaitState(f) { self.hasPlaintext(f, id: nextId, text: "fixture-next-realtime") }
        XCTAssertEqual(f.api.synced, syncsBeforeDelivery)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testFailedInvitationFetchKeepsExternalJoinBlockedUntilCatchupCanRetry() throws {
        let cid = "team:project:invite-sync-failure", id = try ChannelId(cid: cid)
        let f = try fixture(rows: [row(cid)], groups: [])
        try persistInvitationAccount(in: f)
        f.api.acceptedMembership = row(cid)
        f.api.holdSyncScope = cid
        f.api.heldSyncFailure = true
        f.repo.reconcileAcceptedMembership(in: id)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        f.api.lock.lock()
        let first = f.api.syncReply; f.api.syncReply = nil
        f.api.lock.unlock()
        try XCTUnwrap(first)()
        awaitState(f) { f.repo.readiness(for: id) == .infrastructureRetryable }
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))
        f.repo.ensureE2eeReady(for: id) { _ in }
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        XCTAssertEqual(f.api.synced, [Set([cid]), Set([cid])])
        f.api.lock.lock()
        let retry = f.api.syncReply; f.api.syncReply = nil
        f.api.lock.unlock()
        try XCTUnwrap(retry)()
        awaitState(f) { f.repo.readiness(for: id) == .infrastructureRetryable }
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testFirstBatchAfterFreshJoinIncludesItsCanonicalCommitWithoutPresyncOrOpen() throws {
        try firstJoinCursor(canonicalReceipt: false)
    }

    func testPeerRealtimeCommitBeforeFirstCatchupStillFinalizesExactOwnJoinReceipt() throws {
        try advancedJoinCatchup()
    }

    func testHistoricalCommitCannotFinalizeUnmergedJoinReceipt() throws {
        try advancedJoinCatchup(unmergedReceipt: true)
    }

    func testHistoricalCommitFromOtherDeviceCannotFinalizeRetainedJoinReceipt() throws {
        try advancedJoinCatchup(otherDevice: true)
    }

    func testPreviouslySupersededOwnJoinCompletesWithoutReplayingCommitOrNewJoin() throws {
        try advancedJoinCatchup(previouslySuperseded: true)
    }

    private func advancedJoinCatchup(unmergedReceipt: Bool = false, otherDevice: Bool = false,
                                    previouslySuperseded: Bool = false) throws {
        let cid = "team:project:join-advanced-before-catchup", peer = try Peer("team:project:join-advanced-before-catchup")
        let f = try fixture(rows: [row(cid)], groups: [])
        let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
        f.api.groupInfo = ["channel": row(cid)["channel"] ?? [:], "group_info": info.base64EncodedString(),
            "epoch": peer.group.epoch(), "hash": SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined(),
            "is_stale": false, "group_generation": 0, "external_join_prerequisite": ["reason": "active_member_recovery"]]
        f.api.holdSyncScope = cid
        f.api.onSubmission = { body in
            let ownDevice = try XCTUnwrap(f.client.currentDeviceId)
            let commit = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            _ = try peer.group.processMessage(provider: peer.provider, msg: commit)
            try peer.group.saveState(provider: peer.provider)
            f.api.setEvents([["event_id": f.api.commitEventId, "created_at": "2026-11-19T00:00:01Z", "type": "protocol",
                "data": ["type": "external_commit", "epoch": body["epoch"] ?? 1, "group_generation": 0,
                    "created_at": "2026-11-19T00:00:01Z", "commit": body["commit"] ?? "",
                    "device_id": otherDevice ? "other-device" : ownDevice,
                    "user": ["id": self.user, "project_id": "project"]]]], scope: cid)
        }
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        let inbox = E2eeDurableInboxStore(database: f.db)
        let receipt = try XCTUnwrap(inbox.localJoinReceiptProof(accountId: user, scopeCid: cid))
        XCTAssertEqual(receipt.status, .merged)

        let commit = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
        try peer.group.mergePendingCommit(provider: peer.provider)
        try peer.group.saveState(provider: peer.provider)
        let wire: [String: Any] = ["type": "protocol", "cid": cid,
            "event_id": "12345678-1234-4234-8234-123456789099", "created_at": "2026-11-19T00:00:02Z",
            "protocol_data": ["type": "commit", "epoch": peer.group.epoch(), "group_generation": 0,
                "user": ["id": "fixture-peer", "project_id": "project"], "device_id": "peer-device",
                "commit": commit.commit.base64EncodedString()]]
        let payload = try JSONDecoder.default.decode(EventPayload.self, from: JSONSerialization.data(withJSONObject: wire))
        var event = try MLSEvent(cid: ChannelId(cid: cid), parentCid: nil, topicCids: [], user: nil,
            mlsProtocol: XCTUnwrap(payload.mlsProtocol), createdAt: XCTUnwrap(payload.createdAt))
        event.protocolEnvelope = try XCTUnwrap(payload.mlsSyncEnvelope)
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: event)
        awaitState(f) { (try? self.fEpoch(f, cid: cid)) == peer.group.epoch() }
        XCTAssertGreaterThan(peer.group.epoch(), receipt.epoch)
        XCTAssertNotNil(try inbox.localJoinReceiptProof(accountId: user, scopeCid: cid))

        if previouslySuperseded {
            // Preserve exactly the persisted state left by the old historical branch. A
            // duplicate page will not put this already-applied event back in the pending queue.
            f.api.lock.lock(); let stored = f.api.events[cid] ?? []; f.api.lock.unlock()
            let raw = try XCTUnwrap(stored.first)
            let own = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: JSONSerialization.data(withJSONObject: raw))
            _ = try inbox.persistPage(accountId: user, scopeCid: cid, events: [own], hasMore: false,
                nextCursor: .init(createdAt: own.createdAtRaw, eventId: own.eventId))
            try inbox.markCommitSuperseded(accountId: user, scopeCid: cid, envelope: own,
                ciphertextHash: receipt.commitHash, targetEpoch: receipt.epoch)
            XCTAssertEqual(try inbox.commitPersistenceProof(accountId: user, scopeCid: cid, eventId: own.eventId)?.mlsStatePersisted, false)
        }

        if unmergedReceipt {
            // Model a crash after provider installation but before the durable merged checkpoint.
            try f.db.writeAndWait { session in
                let context = try XCTUnwrap(session as? NSManagedObjectContext)
                let stored = try XCTUnwrap(E2eeLocalJoinReceiptDTO.load(accountId: self.user, scopeCid: cid, context: context))
                stored.status = E2eeLocalJoinReceiptStatus.serverAccepted.rawValue
            }
        }

        let duringId = "12345678-1234-4234-8234-123456789097"
        let during = try peer.message(duringId, at: "2026-11-19T00:00:03Z", text: "arrived-after-http-admission")
        try injectSocket(during, into: f)
        XCTAssertFalse(hasPlaintext(f, id: duringId, text: "arrived-after-http-admission"))

        f.api.lock.lock(); let response = f.api.syncReply; f.api.syncReply = nil; f.api.holdSyncScope = nil; f.api.lock.unlock()
        response?()
        awaitState(f) { ["done", "partial"].contains(f.repo.sessionProgress.snapshot?.status ?? "") }
        if unmergedReceipt || otherDevice {
            XCTAssertEqual(f.repo.sessionProgress.snapshot?.status, "partial")
            XCTAssertNotNil(try inbox.localJoinReceiptProof(accountId: user, scopeCid: cid))
            XCTAssertNotEqual(try inbox.commitPersistenceProof(accountId: user, scopeCid: cid, eventId: f.api.commitEventId)?.mlsStatePersisted, true)
            XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
            XCTAssertEqual(f.api.externalJoins, 1)
            return
        }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.status, "done")
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 1)
        XCTAssertNil(try inbox.localJoinReceiptProof(accountId: user, scopeCid: cid))
        XCTAssertEqual(try inbox.commitPersistenceProof(accountId: user, scopeCid: cid, eventId: f.api.commitEventId)?.mlsStatePersisted, true)
        XCTAssertEqual(try inbox.localJoinBoundary(accountId: user, scopeCid: cid)?.eventId, f.api.commitEventId)
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        XCTAssertEqual(f.api.externalJoins, 1)
        XCTAssertEqual(f.api.synced.count, 1, "Realtime delivery and receipt completion must not request another sync")
        awaitState(f) { self.hasPlaintext(f, id: duringId, text: "arrived-after-http-admission") }
        let message = try peer.message("12345678-1234-4234-8234-123456789098", at: "2026-11-19T00:00:04Z", text: "after-advanced-join")
        try injectSocket(message, into: f)
        awaitState(f) { self.hasPlaintext(f, id: "12345678-1234-4234-8234-123456789098", text: "after-advanced-join") }
    }

    func testFirstBatchUsesCanonicalReceiptSecondAndIncludesExactCommit() throws {
        try firstJoinCursor(canonicalReceipt: true)
    }

    func testInvalidReceiptContextRetainsConservativeFirstSync() throws {
        try firstJoinCursor(canonicalReceipt: true, corruptContext: true)
    }

    private func firstJoinCursor(canonicalReceipt: Bool, corruptContext: Bool = false) throws {
        let cid = "team:project:fresh-first-cursor", peer = try Peer("team:project:fresh-first-cursor")
        let f = try fixture(rows: [row(cid)], groups: [])
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.api.corruptReceiptContext = corruptContext
        let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
        f.api.groupInfo = ["channel": row(cid)["channel"] ?? [:], "group_info": info.base64EncodedString(),
            "epoch": peer.group.epoch(), "hash": SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined(),
            "is_stale": false, "group_generation": 0, "external_join_prerequisite": ["reason": "active_member_recovery"]]
        f.api.onSubmission = { body in
            let commit = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            _ = try peer.group.processMessage(provider: peer.provider, msg: commit)
            try peer.group.saveState(provider: peer.provider)
            if canonicalReceipt { f.api.receiptAcceptedAt = UInt64(Date().timeIntervalSince1970) }
            let time = f.api.receiptAcceptedAt.map { format.string(from: Date(timeIntervalSince1970: Double($0) + 0.15)) } ?? "2026-11-19T00:00:01Z"
            f.api.setEvents([["event_id": f.api.commitEventId, "created_at": time, "type": "protocol",
                "data": ["type": "external_commit", "epoch": body["epoch"] ?? 1, "group_generation": 0,
                    "created_at": time, "commit": body["commit"] ?? "",
                    "device_id": try XCTUnwrap(f.client.currentDeviceId), "user": ["id": self.user, "project_id": "project"]]]], scope: cid)
        }
        // Unlike the older unconditional fixture page, honor the requested cursor:
        // a timestamp after the commit must not magically return that commit.
        f.api.syncPayload = { body in
            var channels: [String: Any] = [:]
            for (scope, cursor) in body.cursors {
                if canonicalReceipt && !corruptContext, let at = f.api.receiptAcceptedAt {
                    XCTAssertEqual(cursor.createdAt, format.string(from: Date(timeIntervalSince1970: Double(at))))
                    XCTAssertEqual(cursor.eventId, "00000000-0000-0000-0000-000000000000", "Include the entire accepted second, including the exact Commit")
                } else if corruptContext {
                    XCTAssertLessThan(cursor.createdAt, "2026-11-20", "Untrusted optional context cannot select a later initial boundary")
                }
                f.api.lock.lock(); let stored = f.api.events[scope] ?? []; f.api.lock.unlock()
                let page = stored.filter {
                    let time = $0["created_at"] as? String ?? ""
                    return time > cursor.createdAt || (time == cursor.createdAt && ($0["event_id"] as? String ?? "") > cursor.eventId)
                }
                let next: Any = page.last.map { ["created_at": $0["created_at"]!, "event_id": $0["event_id"]!] as Any } ?? NSNull()
                channels[scope] = ["events": page, "has_more": false, "next_cursor": next]
            }
            return ["channels": channels]
        }
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { ["done", "partial"].contains(f.repo.sessionProgress.snapshot?.status ?? "") }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.status, "done")
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 1)
        XCTAssertEqual(f.api.externalJoins, 1)
        XCTAssertEqual(f.api.synced.count, 1)
        XCTAssertNil(try E2eeDurableInboxStore(database: f.db).localJoinReceiptProof(accountId: user, scopeCid: cid))
    }

    func testStandardChannelsShareTotalButNeverEnterNativeBootstrap() throws {
        let secure = "team:project:secure", standard = "team:project:standard", child = "topic:project:standard-child"
        var plain = row(standard, encrypted: false, topics: [row(child, parent: standard, role: nil, encrypted: false)])
        var metadata = try XCTUnwrap(plain["channel"] as? [String: Any]); metadata["member_capabilities"] = ["send-message"]
        plain["channel"] = metadata
        let f = try fixture(rows: [row(secure), plain], groups: [secure])
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "done" }
        let state = try XCTUnwrap(f.repo.sessionProgress.snapshot)
        XCTAssertEqual(state.totalChannels, 3); XCTAssertEqual(state.readyChannels, 3)
        XCTAssertEqual(state.standardChannels, 2); XCTAssertEqual(state.totalScopes, 1)
        XCTAssertEqual(f.api.discovered, [secure: 1]); XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertThrowsError(try f.client.loadGroup(with: standard))
        XCTAssertThrowsError(try f.client.loadGroup(with: child))
    }

    func testBootstrapScopeMetadataReadDoesNotWaitForBusyMainQueue() throws {
        XCTAssertTrue(Thread.isMainThread)
        let root = "team:project:main-independent", topic = "topic:project:main-independent"
        let f = try fixture(rows: [row(root, topics: [row(topic, parent: root, role: nil)])], groups: [root])
        f.api.holdScope = root
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        let entered = DispatchSemaphore(value: 0), completed = DispatchSemaphore(value: 0)
        let topicId = try ChannelId(cid: topic)
        let finished = expectation(description: "Scope metadata worker finishes")
        DispatchQueue.global().async {
            entered.signal()
            XCTAssertEqual(f.repo.mlsGroupCid(for: topicId).rawValue, root)
            completed.signal(); finished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        // Deliberately occupy main while a background bootstrap reads committed metadata.
        // Release it after the assertion even on RED, so the fixture cannot hang teardown.
        XCTAssertEqual(completed.wait(timeout: .now() + 1), .success,
            "Background readiness metadata must not synchronously wait for the UI queue")
        wait(for: [finished], timeout: 5)
        releaseHead(f)
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "done" }
    }

    func testCompleteMetadataInventoryContinuesAllScopesWithoutScrollOrOpenAndFailuresDoNotStopTail() throws {
        let ids = (0..<12).map { String(format: "team:project:scope-%02d", $0) }
        let inherited = row("topic:project:general", parent: ids[0], scope: ids[0], role: nil)
        let child = row("topic:project:child", parent: ids[0], scope: ids[0], role: nil)
        let gated = row("topic:project:gated", parent: ids[0], scope: "topic:project:gated")
        var roots = ids.map { row($0) }
        roots[0] = row(ids[0], topics: [inherited, child, gated])
        let f = try fixture(rows: roots, topics: [gated], groups: Array(ids.dropLast()) + ["topic:project:gated"])
        f.api.failures = [ids[11]]; f.api.blocked = [ids[5]]; f.api.holdTopicPage = true
        let visible = expectation(description: "Root rows are usable while inventory is incomplete")
        f.updater.update(channelListQuery: query(), userId: user) { result in
            XCTAssertEqual(try? result.get().count, 12)
            XCTAssertNil(f.repo.sessionProgress.snapshot?.totalChannels)
            visible.fulfill()
        }
        wait(for: [visible], timeout: 5)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.topicReply != nil }
        f.api.lock.lock(); let reply = f.api.topicReply; f.api.topicReply = nil; f.api.lock.unlock(); reply?()
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "partial" && f.repo.sessionProgress.snapshot?.settledScopes == 13 }
        let state = try XCTUnwrap(f.repo.sessionProgress.snapshot)
        XCTAssertEqual(f.api.pages["roots"], [0, 5, 10])
        XCTAssertEqual(state.totalChannels, 15)
        XCTAssertEqual(state.totalScopes, 13)
        XCTAssertEqual(state.readyChannels, 13)
        XCTAssertEqual(state.blockedChannels, 1); XCTAssertEqual(state.failedChannels, 1)
        XCTAssertEqual(f.api.discovered.count, 13)
        XCTAssertTrue(f.api.discovered.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(f.api.externalJoins, 0, "Valid restored groups do not External Join")
        let cycle = state.cycleId
        for _ in 0..<12 { f.repo.handleNewEncryptedChannels(try ids.map { try ChannelId(cid: $0) }) }
        let checked = expectation(description: "Serialized discovery callbacks drained")
        f.repo.localGroupEpoch(for: try ChannelId(cid: ids[0])) { _ in checked.fulfill() }
        wait(for: [checked], timeout: 5)
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.cycleId, cycle)
        XCTAssertTrue(f.api.discovered.values.allSatisfy { $0 == 1 })
    }

    func testSessionPreparationRemainsUnnumberedUntilTheWholeCatchupBatchStarts() throws {
        let ids = (0..<8).map { "team:project:phase-\($0)" }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.api.holdScope = ids[0]; f.api.holdSyncScope = ids[7]
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        let cycle = f.repo.sessionProgress.snapshot?.cycleId
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.phase, "preparing")
        releaseHead(f)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.phase, "readiness")
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.cycleId, cycle)
        XCTAssertEqual(f.api.synced.map(\.count), [8])
        f.api.lock.lock(); let reply = f.api.syncReply; f.api.syncReply = nil; f.api.lock.unlock(); reply?()
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "done" }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 8)
    }

    func testForegroundOpenUsesCommittedGroupForRootDirectAndBothTopicTypes() throws {
        let root = "team:project:foreground"
        let direct = "messaging:project:foreground-direct"
        let inherited = "topic:project:foreground-inherited"
        let independent = "topic:project:foreground-independent"
        let standard = "team:project:foreground-standard"
        let plainTopic = "topic:project:foreground-plain-topic"
        let rows = [row(root), row(direct), row(inherited, parent: root, scope: root),
                    row(independent, parent: root, scope: independent), row(standard, encrypted: false),
                    row(plainTopic, parent: standard, encrypted: false)]
        let f = try fixture(rows: rows, groups: [root, direct, independent])
        let snapshot = try payload(rows)
        let topicId = try ChannelId(cid: inherited)
        let missing = expectation(description: "Missing topic never starts discovery against its own CID")
        f.repo.prepareForegroundConversation(topicId) { state in
            XCTAssertNil(state)
            missing.fulfill()
        }
        wait(for: [missing], timeout: 5)
        XCTAssertTrue(f.api.discovered.isEmpty)

        try f.db.writeAndWait { session in
            for row in snapshot.channels { _ = try session.saveChannel(payload: row, query: nil, cache: nil) }
        }
        for raw in [standard, plainTopic] {
            let ignored = expectation(description: "Standard timeline does not start MLS")
            f.repo.prepareForegroundConversation(try ChannelId(cid: raw)) { state in
                XCTAssertNil(state)
                ignored.fulfill()
            }
            wait(for: [ignored], timeout: 5)
        }
        XCTAssertTrue(f.api.discovered.isEmpty)

        for raw in [inherited, root, direct, independent] {
            let opened = expectation(description: "Visible timeline becomes usable in this process")
            let cid = try ChannelId(cid: raw)
            f.repo.prepareForegroundConversation(cid) { state in
                XCTAssertEqual(state, .ready)
                opened.fulfill()
            }
            wait(for: [opened], timeout: 8)
            XCTAssertNoThrow(try f.repo.encryptedMessage(E2ePayload(text: "fixture", attachments: [], stickerUrl: nil), in: cid))
        }
        XCTAssertEqual(f.api.discovered, [root: 1, direct: 1, independent: 1])
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testForegroundInstalledGroupDoesNotWaitForUnrelatedDiscovery() throws {
        let head = "team:project:foreground-busy"
        let root = "team:project:foreground-local"
        let rows = [row(head), row(root)]
        let f = try fixture(rows: rows, groups: [head, root])
        let channels = try payload(rows).channels
        try f.db.writeAndWait { session in
            for row in channels { _ = try session.saveChannel(payload: row, query: nil, cache: nil) }
        }
        let control = try JSONDecoder().decode(MlsRecoveryControl.self, from: JSONSerialization.data(withJSONObject: [
            "incident_id": "00000000-0000-4000-8000-000000000001", "recovery_action": "none",
            "recovery_revision": "1", "repair_retry_until": NSNull()
        ]))
        let identity = try XCTUnwrap(f.client.identity)
        let signer = SHA256.hash(data: identity.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        let checkpoint = MlsRecoveryControlCheckpoint(userId: user, deviceId: try XCTUnwrap(f.client.currentDeviceId),
            signerSha256: signer, cid: root, generation: 0, groupId: nil, control: control)
        _ = try f.client.recoveryControlStore().observe(checkpoint, assertCurrent: {})

        f.api.holdScope = head
        let held = try ChannelId(cid: head)
        f.repo.ensureE2eeReady(for: held) { _ in }
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        defer { releaseHead(f) }

        let opened = expectation(description: "Local proof settles before unrelated HTTP resumes")
        f.repo.prepareForegroundConversation(try ChannelId(cid: root)) { state in
            XCTAssertEqual(state, .ready)
            opened.fulfill()
        }
        wait(for: [opened], timeout: 5)
        XCTAssertEqual(f.api.discovered, [head: 1])
        XCTAssertTrue(f.api.synced.isEmpty)
    }

    func testAcceptedWelcomeBecomesReadyWhileOldDiscoveryIsHeld() throws {
        try assertAcceptedInvitationWhileOldDiscoveryIsHeld(useWelcome: true)
    }

    func testAcceptedExternalJoinBecomesReadyWhileOldDiscoveryIsHeld() throws {
        try assertAcceptedInvitationWhileOldDiscoveryIsHeld(useWelcome: false)
    }

    private func assertAcceptedInvitationWhileOldDiscoveryIsHeld(useWelcome: Bool) throws {
        let head = "team:project:held-first-login"
        let old = [head, "team:project:queued-first-login"]
        let scope = "team:project:foreground-invitation"
        let cid = try ChannelId(cid: scope)
        let peer = try Peer(scope)
        var welcome: [String: Any] = [:]
        let f = try fixture(rows: old.map { row($0) }, groups: old, prepare: { client in
            if useWelcome { welcome = try peer.welcome(client, user: self.user, at: "2026-11-19T00:00:01Z").0 }
        })
        try persistInvitationAccount(in: f)
        let pending = try payload([row(scope, role: "pending")]).channels[0]
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: pending, query: nil, cache: nil)
        }
        let firstId = "00000000-0000-4000-8000-000000000003"
        let text = "held discovery peer message"
        let firstWelcomeMessage: [String: Any]?
        if useWelcome {
            let first = try peer.message(firstId, at: "2026-11-19T00:00:02Z", text: text)
            firstWelcomeMessage = first
            f.api.setEvents([welcome, first], scope: scope)
            f.api.holdSyncScope = scope
        } else {
            firstWelcomeMessage = nil
            let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
            f.api.groupInfo = ["channel": row(scope)["channel"] ?? [:], "group_info": info.base64EncodedString(),
                "epoch": peer.group.epoch(), "hash": SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined(),
                "is_stale": false, "group_generation": 0, "external_join_prerequisite": ["reason": "active_member_recovery"]]
            f.api.onSubmission = { body in
                let encoded = try XCTUnwrap(body["commit"] as? String)
                let commit = try XCTUnwrap(Data(base64Encoded: encoded))
                _ = try peer.group.processMessage(provider: peer.provider, msg: commit)
                try peer.group.saveState(provider: peer.provider)
            }
            f.api.holdSubmission = true
        }
        f.api.acceptedMembership = row(scope)
        f.api.holdScope = head
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }

        let updater = ChannelUpdater(channelRepository: .init(database: f.db, apiClient: f.api),
            callRepository: .init(apiClient: f.api), e2eRepository: f.repo,
            paginationStateHandler: MessagesPaginationStateHandler(), database: f.db, apiClient: f.api)
        let accepted = expectation(description: "Accept HTTP completes with old discovery still held")
        updater.acceptInvite(cid: cid) { error in XCTAssertNil(error); accepted.fulfill() }
        wait(for: [accepted], timeout: 5)
        f.api.lock.lock(); let requests = f.api.acceptRequests; f.api.lock.unlock()
        XCTAssertEqual(requests, [cid])
        awaitState(f) {
            let context = f.db.backgroundReadOnlyContext
            return context.performAndWait { ChannelDTO.load(cid: cid, context: context)?.membership?.isJoined == true }
        }
        let opened = expectation(description: "New scope reaches Ready before old discovery resumes")
        f.repo.prepareForegroundConversation(cid) { state in
            XCTAssertEqual(state, .ready)
            opened.fulfill()
        }
        if let first = firstWelcomeMessage {
            awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
            XCTAssertFalse(f.client.isGroupLoaded(cid: scope))
            try injectSocket(first, into: f)
            XCTAssertFalse(hasPlaintext(f, id: firstId, text: text))
            f.api.lock.lock()
            let finish = f.api.syncReply
            f.api.syncReply = nil
            f.api.holdSyncScope = nil
            f.api.lock.unlock()
            try XCTUnwrap(finish)()
        } else {
            awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.submitReply != nil }
            let candidate = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: scope))
            XCTAssertFalse(f.client.isGroupLoaded(cid: scope))
            let body = try XCTUnwrap(f.api.submitted)
            let commitTime = "2026-11-19T00:00:01Z"
            let commit: [String: Any] = ["event_id": f.api.commitEventId, "created_at": commitTime, "type": "protocol",
                "data": ["type": "external_commit", "epoch": body["epoch"] ?? 1, "created_at": commitTime,
                    "group_generation": 0, "commit": body["commit"] ?? "",
                    "device_id": try XCTUnwrap(f.client.currentDeviceId), "user": ["id": user, "project_id": "project"]]]
            let first = try peer.message(firstId, at: "2026-11-19T00:00:02Z", text: text)
            f.api.setEvents([commit, first], scope: scope)
            try injectSocket(first, into: f)
            let context = f.db.backgroundReadOnlyContext
            XCTAssertTrue(context.performAndWait {
                MessageDTO.load(id: firstId, context: context)?.encryptedData != nil
            }, "Realtime must retain the first ciphertext before receipt activation")
            XCTAssertFalse(hasPlaintext(f, id: firstId, text: text))
            XCTAssertEqual(f.client.loadPendingGenerationJoin(cid: scope)?.externalJoinBody, candidate.externalJoinBody)
            f.api.lock.lock(); let finish = f.api.submitReply; f.api.submitReply = nil; f.api.lock.unlock()
            try XCTUnwrap(finish)()
        }
        wait(for: [opened], timeout: 8)
        awaitState(f) { self.hasPlaintext(f, id: firstId, text: text) }
        XCTAssertTrue(hasPlaintext(f, id: firstId, text: text))
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
            request.predicate = NSPredicate(format: "id == %@", firstId)
            XCTAssertEqual(try context.count(for: request), 1)
        }
        f.api.lock.lock(); let wasStillHeld = f.api.scopeReply != nil; f.api.lock.unlock()
        XCTAssertTrue(wasStillHeld)
        XCTAssertEqual(f.api.discovered[scope], 1)
        let acceptedScopeReads = Array(repeating: Set([scope]), count: useWelcome ? 1 : 2)
        XCTAssertEqual(f.api.synced, acceptedScopeReads)
        XCTAssertEqual(f.api.externalJoins, useWelcome ? 0 : 1)
        let reply = E2ePayload(text: "first outgoing after Ready", attachments: [], stickerUrl: nil)
        let (ciphertext, epoch) = try f.repo.encryptedMessage(reply, in: cid)
        XCTAssertEqual(epoch, Int(peer.group.epoch()))
        let processed = try peer.group.processMessage(provider: peer.provider, msg: Data(ciphertext))
        let cleartext = try XCTUnwrap(processed.content)
        XCTAssertEqual(try JSONDecoder.default.decode(E2ePayload.self, from: cleartext), reply)
        releaseHead(f)
        awaitState(f) { old.allSatisfy { raw in
            (try? ChannelId(cid: raw)).map { f.repo.readiness(for: $0) == .ready } ?? false
        } }
        XCTAssertEqual(f.api.discovered, Dictionary(uniqueKeysWithValues: (old + [scope]).map { ($0, 1) }))
        XCTAssertEqual(f.api.synced, acceptedScopeReads + [Set(old)])
    }

    func testConcurrentOpenUsesAlreadyAdmittedScopeAndOldSessionResponseCannotPublish() throws {
        let ids = (0..<8).map { "team:project:scope-\($0)" }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.api.holdScope = ids[0]
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        let opened = expectation(description: "Open shares tail bootstrap")
        f.repo.ensureE2eeReady(for: try ChannelId(cid: ids[7])) { state in XCTAssertEqual(state, .ready); opened.fulfill() }
        f.api.lock.lock(); let reply = f.api.scopeReply; f.api.scopeReply = nil; f.api.lock.unlock(); reply?()
        wait(for: [opened], timeout: 8)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 8 }
        XCTAssertEqual(f.api.discovered.count, 8)
        XCTAssertTrue(f.api.discovered.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(f.api.externalJoins, 0)

        let oldOwner = f.repo.sessionProgress.owner
        f.repo.sessionProgress.invalidate()
        f.repo.sessionProgress.record(scope: ids[0], result: .ready, owner: oldOwner)
        XCTAssertNil(f.repo.sessionProgress.snapshot)
    }

    func testCatchupTransportFailureNeverCountsTheRequestedLocalGroupsReady() throws {
        let ids = (0..<25).map { String(format: "team:project:scope-%02d", $0) }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        // Fail both 20-scope chunks (`scope-00..19` and `scope-20..24`) so no chunk delivers.
        f.api.syncFailures = [ids[3], ids[22]]
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.settledScopes == 25 }
        // The one session request failed: no successful delivery exists for any scope.
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 0)
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.failedChannels, 25)
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.status, "partial")
        XCTAssertEqual(f.api.discovered.count, 25)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testRealtimeDemandDuringInventoryPreparationSharesTheTwoExistingCatchupBatches() throws {
        let ids = (0..<26).map { String(format: "team:project:realtime-%02d", $0) }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.api.holdScope = ids[0]
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        for id in ids {
            // The protocol notification is a wakeup; preparation already owns its scope.
            f.repo.performE2eChannelSync(cid: try ChannelId(cid: id))
        }
        XCTAssertTrue(f.api.synced.isEmpty, "Realtime cannot start competing HTTP during admitted preparation")
        releaseHead(f)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 26 && !f.repo.sessionProgress.hasPendingWork }
        XCTAssertEqual(f.api.synced.map(\.count), [20, 6])
        XCTAssertEqual(f.api.synced.reduce(into: Set<String>()) { $0.formUnion($1) }, Set(ids))
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testBootstrapAdmittedDuringAccountSyncReusesCompletedDelivery() throws {
        try overlappingAccountSync()
    }

    func testLateProtocolDemandAfterAccountSyncStillFetchesAgain() throws {
        try overlappingAccountSync(lateDemand: true)
    }

    func testProtocolDemandDuringAccountHTTPIsNotCoveredByItsOlderRequest() throws {
        try overlappingAccountSync(inFlightDemand: true)
    }

    func testChangedMembershipAfterAccountSyncCannotReuseOldDelivery() throws {
        try overlappingAccountSync(changedMembership: true)
    }

    func testMembershipChangedDuringAccountHTTPCannotReuseTheOldResponse() throws {
        try overlappingAccountSync(inFlightMembership: true)
    }

    private func overlappingAccountSync(lateDemand: Bool = false, changedMembership: Bool = false, inFlightDemand: Bool = false, inFlightMembership: Bool = false) throws {
        let cid = "team:project:overlap"
        let f = try fixture(rows: [row(cid)], groups: [cid])
        let saved = try payload([row(cid)])
        try f.db.writeAndWait { session in _ = try session.saveChannel(payload: saved.channels[0], query: nil, cache: nil) }
        f.api.holdSyncScope = cid
        f.repo.performE2eSync(trigger: "fixture_reconnect")
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        f.api.holdScope = cid
        f.repo.handleNewEncryptedChannels([try ChannelId(cid: cid)])
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        if inFlightDemand { f.repo.performE2eChannelSync(cid: try ChannelId(cid: cid)) }
        if inFlightMembership {
            try f.db.writeAndWait { session in
                session.channel(cid: try ChannelId(cid: cid))?.membership?.memberCreatedAt = Date(timeIntervalSince1970: 1795046401).bridgeDate
            }
        }
        f.api.lock.lock(); let reply = f.api.syncReply; f.api.syncReply = nil; f.api.holdSyncScope = nil; f.api.lock.unlock()
        reply?()
        awaitState(f) { !f.repo.sessionProgress.hasPendingWork }
        if lateDemand { f.repo.performE2eChannelSync(cid: try ChannelId(cid: cid)) }
        if changedMembership {
            try f.db.writeAndWait { session in
                session.channel(cid: try ChannelId(cid: cid))?.membership?.memberCreatedAt = Date(timeIntervalSince1970: 1795046401).bridgeDate
            }
        }
        let ready = expectation(description: "Shared delivery still requires actual native readiness")
        f.repo.ensureE2eeReady(for: try ChannelId(cid: cid)) { state in XCTAssertEqual(state, .ready); ready.fulfill() }
        releaseHead(f)
        wait(for: [ready], timeout: 8)
        awaitState(f) { !f.repo.sessionProgress.hasPendingWork }
        XCTAssertEqual(f.api.synced.map(\.count), lateDemand || changedMembership || inFlightDemand || inFlightMembership ? [1, 1] : [1])
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testRealtimeDuringTransportRetainsOneTrailingCatchup() throws {
        let cid = "team:project:late-realtime"
        let f = try fixture(rows: [row(cid)], groups: [cid])
        f.api.holdSyncScope = cid
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        for _ in 0..<12 { f.repo.performE2eChannelSync(cid: try ChannelId(cid: cid)) }
        XCTAssertEqual(f.api.synced.count, 1)
        f.api.lock.lock(); let reply = f.api.syncReply; f.api.syncReply = nil; f.api.holdSyncScope = nil; f.api.lock.unlock()
        reply?()
        awaitState(f) { f.api.synced.count == 2 && !f.repo.sessionProgress.hasPendingWork }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 1)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    private func protocolHint(_ byte: Int = 1) throws -> MLSProtocolMessagePayload {
        // Wake-up metadata only: the mock response remains empty and cannot
        // advance native state from these unauthenticated bytes.
        let value: [String: Any] = ["type": "commit", "epoch": 1, "group_generation": 0,
            "user": ["id": "peer", "project_id": "project"], "device_id": "peer-device", "commit": [byte]]
        return try JSONDecoder.default.decode(MLSProtocolMessagePayload.self, from: JSONSerialization.data(withJSONObject: value))
    }

    func testDuplicateProtocolNotificationsDuringHTTPDoNotReadAnEmptyTrailingPage() throws {
        try protocolNotificationBurst()
    }

    func testDifferentProtocolThenOldDuplicateStillRetainsTheNewDemand() throws {
        try protocolNotificationBurst(distinctThenOld: true)
    }

    func testDuplicateProtocolAfterFailedHTTPKeepsItsPendingRetry() throws {
        try protocolNotificationBurst(failed: true)
    }

    func testExplicitRepairCompletionIsNotLostWhenDuplicateProtocolIsCovered() throws {
        try protocolNotificationBurst(explicitRepair: true)
    }

    private func protocolNotificationBurst(distinctThenOld: Bool = false, failed: Bool = false, explicitRepair: Bool = false) throws {
        let raw = "team:project:duplicate-protocol", cid = try ChannelId(cid: raw)
        let f = try fixture(rows: [row(raw)], groups: [raw])
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 1 && !f.repo.sessionProgress.hasPendingWork }
        let epoch = try f.client.loadGroup(with: raw).epoch(), hint = try protocolHint()
        f.api.holdSyncScope = raw
        f.repo.performE2eChannelSync(cid: cid, protocolEvent: hint)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        for _ in 0..<12 { f.repo.performE2eChannelSync(cid: cid, protocolEvent: hint) }
        if distinctThenOld {
            f.repo.performE2eChannelSync(cid: cid, protocolEvent: try protocolHint(2))
            f.repo.performE2eChannelSync(cid: cid, protocolEvent: hint)
        }
        let repaired = expectation(description: "Explicit completion survives duplicate filtering")
        if explicitRepair { f.repo.repairLiveScope(cid) { _ in repaired.fulfill() } }
        else { repaired.fulfill() }
        f.api.lock.lock()
        let reply = f.api.syncReply; f.api.syncReply = nil; f.api.holdSyncScope = nil
        f.api.heldSyncFailure = failed
        f.api.lock.unlock()
        reply?()
        f.api.heldSyncFailure = false
        wait(for: [repaired], timeout: 8)
        awaitState(f) { !f.repo.sessionProgress.hasPendingWork }
        XCTAssertEqual(f.api.synced.map(\.count), distinctThenOld || failed || explicitRepair ? [1, 1, 1] : [1, 1])
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertEqual(try f.client.loadGroup(with: raw).epoch(), epoch, "A wake-up hint cannot advance the native epoch")
    }

    func testDeliveredInviteDoesNotRescheduleTheBootstrapTransport() throws {
        let cid = "team:project:historical-invite"
        let f = try fixture(rows: [row(cid)], groups: [cid])
        f.api.events[cid] = [["event_id": "00000000-0000-4000-8000-000000000031",
            "created_at": "2026-11-19T00:01:00Z", "type": "invite_rejected",
            "data": ["mls_enabled": true, "member": ["user_id": "other", "user": ["id": "other", "project_id": "project"], "channel_role": "member"]]]]
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 1 && !f.repo.sessionProgress.hasPendingWork }
        XCTAssertEqual(f.api.synced.map(\.count), [1], "A delivered invite is not a new realtime wakeup")
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testFullSyncProcessesAllFortyFiveScopesInBoundedBatchesDuringQueuedBootstrap() throws {
        let ids = (0..<45).map { String(format: "team:project:scope-%02d", $0) }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.api.holdScope = ids[0]; f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }
        let cycle = f.repo.sessionProgress.snapshot?.cycleId
        f.repo.performE2eSync(trigger: "fixture_reconnect")
        XCTAssertTrue(f.api.synced.isEmpty, "Reconnect joins the admitted preparation before batch transport")
        releaseHead(f)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 45 }
        XCTAssertEqual(Array(f.api.synced.prefix(3)).map(\.count), [20, 20, 5])
        XCTAssertEqual(f.api.synced.prefix(3).reduce(into: Set<String>()) { $0.formUnion($1) }, Set(ids))
        XCTAssertEqual(f.api.synced.count, 3)
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.cycleId, cycle)
        XCTAssertEqual(f.api.discovered.count, 45)
        XCTAssertTrue(f.api.discovered.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testRestartUsesDurableBootstrapMilestonesAndEmptyDeltaNeverLoadsAllNativeGroups() throws {
        let ids = (0..<13).map { "team:project:restart-\($0)" }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 13 }
        f.repo.reset()
        let client = CountingMlsClient(storageFolderURL: f.root, deviceIdStore: f.devices,
            userDefaults: f.defaults, importLegacyStorage: false)
        try client.setup(with: user)
        let before = client.groupLoads, discovered = f.api.discovered
        let repo = E2eRepository(database: f.db, eventNotificationCenter: f.center, mlsClient: client, apiClient: f.api)
        let updater = ChannelListUpdater(database: f.db, apiClient: f.api, e2eRepository: repo)
        let loaded = expectation(description: "Restart metadata committed")
        updater.update(channelListQuery: query(), userId: user) { _ in loaded.fulfill() }
        wait(for: [loaded], timeout: 8)
        awaitState(f) { !repo.sessionProgress.isInventoryBootstrapDeferred }
        let batches = f.api.synced.count
        repo.performE2eSync(trigger: "fixture_restart")
        awaitState(f) { f.api.synced.count > batches && !repo.sessionProgress.hasPendingWork }
        XCTAssertEqual(client.groupLoads, before, "Empty delta must not native-load every installed group for popup readiness")
        XCTAssertEqual(f.api.discovered, discovered)
        XCTAssertEqual(f.api.externalJoins, 0)
        XCTAssertNil(repo.sessionProgress.snapshot, "Completed bootstrap is quiet on restart")
        let opened = expectation(description: "Point demand validates only its own group")
        repo.ensureE2eeReady(for: try ChannelId(cid: XCTUnwrap(ids.last))) { _ in opened.fulfill() }
        wait(for: [opened], timeout: 10)
        XCTAssertGreaterThan(client.groupLoads, before)
        XCTAssertEqual(f.api.externalJoins, 0)
        repo.reset()
        try client.setup(with: user)
        // Persisted work is re-read under the new owner, not inherited from a stale in-memory set.
        let reloaded = expectation(description: "Reused repository metadata committed")
        updater.update(channelListQuery: query(), userId: user) { _ in reloaded.fulfill() }
        wait(for: [reloaded], timeout: 8)
        awaitState(f) { !repo.sessionProgress.isInventoryBootstrapDeferred }
        XCTAssertNil(repo.sessionProgress.snapshot)
    }

    func testCompletedScopesBecomeReadyWhileOnlyAGenuineEventPageIsHeld() throws {
        let ids = (0..<45).map { String(format: "team:project:scope-%02d", $0) }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        let tail = ids[44]
        f.api.holdSyncScope = tail; f.api.holdSyncAfter = 3
        f.api.syncPayload = { body in
            let first = body.cursors[tail] != nil && body.cursors.count > 1
            let event: [String: Any] = ["event_id": "00000000-0000-4000-8000-000000000031",
                "created_at": "2026-11-19T00:01:00Z", "type": "invite_rejected",
                "data": ["mls_enabled": true, "member": ["user_id": "other", "user": ["id": "other", "project_id": "project"], "channel_role": "member"]]]
            let channels = body.cursors.mapValues { _ in ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()] as [String: Any] }
            var result = channels
            if first { result[tail] = ["events": [event], "has_more": true,
                "next_cursor": ["created_at": "2026-11-19T00:01:00Z", "event_id": "00000000-0000-4000-8000-000000000031"]] }
            return ["channels": result]
        }
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 44 }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.totalChannels, 45)
        XCTAssertEqual(f.api.synced.map(\.count), [20, 20, 5, 1])
        f.api.lock.lock(); let reply = f.api.syncReply; f.api.syncReply = nil; f.api.holdSyncScope = nil; f.api.lock.unlock()
        reply?()
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 45 }
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testSessionBootstrapDrainsJoinPreparationBeforeItsOwnBatchSyncWithoutReconnect() throws {
        let ids = (0..<45).map { String(format: "team:project:scope-%02d", $0) }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 45 }
        XCTAssertEqual(f.api.synced.map(\.count), [20, 20, 5])
        XCTAssertEqual(f.api.synced.reduce(into: Set<String>()) { $0.formUnion($1) }, Set(ids))
        XCTAssertEqual(f.api.discovered.count, 45)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testNewConnectionResumesTransportFailureOnceWithoutResetOrDuplicateBootstrap() throws {
        let ids = (0..<8).map { "team:project:scope-\($0)" }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.repo.resumeBootstrapAfterConnection("fixture-connection-a")
        f.api.failures = [ids[3]]; f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "partial" }
        let cycle = f.repo.sessionProgress.snapshot?.cycleId
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 7)
        f.api.failures = []
        for _ in 0..<8 { f.repo.resumeBootstrapAfterConnection("fixture-connection-a") }
        XCTAssertEqual(f.api.discovered[ids[3]], 1)
        for _ in 0..<8 { f.repo.resumeBootstrapAfterConnection("fixture-connection-b") }
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 8 }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.cycleId, cycle)
        XCTAssertEqual(f.api.discovered[ids[3]], 2)
        XCTAssertTrue(f.api.discovered.filter { $0.key != ids[3] }.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testZeroEligibleInventoryCompletesWithoutUIJobsOrExternalJoin() throws {
        let f = try fixture(rows: [row("team:project:pending", role: "pending"), row("team:project:blocked", blocked: true)], groups: [])
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "done" }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.totalChannels, 0)
        XCTAssertTrue(f.api.discovered.isEmpty)
        XCTAssertEqual(f.api.externalJoins, 0)
    }

    func testMembershipLostWhileTopicInventoryIsPendingIsNotReintroducedByRootSnapshot() throws {
        let ids = ["team:project:a", "team:project:b"]
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.api.holdTopicPage = true; f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.topicReply != nil }
        try f.db.writeAndWait { session in
            let dto = try XCTUnwrap(session.channel(cid: try ChannelId(cid: ids[0])))
            dto.membership?.channelRoleRaw = MemberRole.pending.rawValue
        }
        f.api.lock.lock(); let reply = f.api.topicReply; f.api.topicReply = nil; f.api.lock.unlock(); reply?()
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "done" }
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.totalChannels, 1)
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 1)
    }

    func testWholeInventoryRejectsDroppedMetadataInsteadOfPublishingShortDecodedPageAsFinal() throws {
        let f = try fixture(rows: [row("team:project:valid"), ["channel": ["invalid": true]]], groups: [])
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "partial" }
        XCTAssertNil(f.repo.sessionProgress.snapshot?.totalChannels)
        XCTAssertTrue(f.api.discovered.isEmpty)
        XCTAssertEqual(f.api.pages["roots"], [0])
        XCTAssertNil(f.api.pages["topics"])
    }

    func testInventoryMembershipAndEffectiveScopesIncludeInheritedTopicsButDoNotBorrowGatedRights() throws {
        let parent = "team:project:parent", own = "topic:project:gated"
        let child = row("topic:project:child", parent: parent, scope: parent, role: nil)
        let gated = row(own, parent: parent, scope: own, role: nil)
        let roots = try payload([row(parent, topics: [child, gated]), row("team:project:pending", role: "pending"),
            row("team:project:blocked", blocked: true), row("team:project:standard", encrypted: false)]).channels
        let initial = E2eeSessionInventory.channels(roots: roots, topics: [], userId: user)
        XCTAssertEqual(initial, [parent: parent, "topic:project:child": parent])
        let full = E2eeSessionInventory.channels(roots: roots, topics: try payload([row(own, parent: parent, scope: own)]).channels, userId: user)
        XCTAssertEqual(full[own], own)
        XCTAssertEqual(full.count, 3)
        XCTAssertTrue(E2eeSessionInventory.channels(roots: roots, topics: [], userId: "other-user").isEmpty)
        let standardGated = row("topic:project:standard-gated", parent: parent, scope: "topic:project:standard-gated", encrypted: false)
        let withStandardGated = try payload([row(parent, topics: [child, standardGated])]).channels
        XCTAssertEqual(E2eeSessionInventory.channels(roots: withStandardGated, topics: [], userId: user), [parent: parent, "topic:project:child": parent])
    }

    func testCanonicalTopicScopePersistsAndLegacyParentFallbackRemains() throws {
        let db = try database(), parent = "team:project:parent", own = "topic:project:gated"
        let rows = try payload([row(parent), row(own, parent: parent, scope: own), row("topic:project:legacy", parent: parent)]).channels
        try db.writeAndWait { session in
            for row in rows { _ = try session.saveChannel(payload: row, query: nil, cache: nil) }
            XCTAssertEqual(session.channel(cid: try ChannelId(cid: own))?.mlsGroupCid, own)
            XCTAssertEqual(session.channel(cid: try ChannelId(cid: "topic:project:legacy"))?.mlsGroupCid, parent)
        }
        var gatedWithoutScope = row("topic:project:gate-only", parent: parent, encrypted: false)
        var detail = try XCTUnwrap(gatedWithoutScope["channel"] as? [String: Any]); detail["gate"] = true; gatedWithoutScope["channel"] = detail
        try db.writeAndWait { session in
            let dto = try session.saveChannel(payload: self.payload([gatedWithoutScope]).channels[0], query: nil, cache: nil)
            XCTAssertEqual(dto.mlsGroupCid, "topic:project:gate-only")
            XCTAssertFalse(dto.isE2eeEnabled)
        }
    }

    func testMalformedMetadataCannotBeDeclaredACompleteInventory() throws {
        let dropped = try payload([row("team:project:valid"), ["channel": ["invalid": true]]])
        XCTAssertFalse(dropped.metadataComplete)
        let nested = try payload([row("team:project:valid", topics: [["channel": ["invalid": true]]])])
        XCTAssertFalse(nested.metadataComplete)
        XCTAssertFalse(try payload([row("topic:project:child", parent: "team:project:parent", scope: "team:project:unrelated")]).metadataComplete)
    }

    func testVersionEightStoreMigratesScopeMetadataWithoutChangingLegacyChannelOrInbox() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scope-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("chat.sqlite")
        let models = try XCTUnwrap(Bundle.ermisChat.url(forResource: "ErmisChatModel", withExtension: "momd"))
        let old = try XCTUnwrap(NSManagedObjectModel(contentsOf: models.appendingPathComponent("ErmisChatModel 8.mom")))
        XCTAssertNil(old.entitiesByName["ChannelDTO"]?.attributesByName["e2eeGroupId"])
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: old)
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: file, options: nil)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let channel = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: context)
            channel.setValue("topic:project:legacy", forKey: "cid"); channel.setValue("team:project:parent", forKey: "parentcid")
            channel.setValue("topic", forKey: "typeRawValue")
            channel.setValue(Date(timeIntervalSince1970: 100), forKey: "createdAt")
            channel.setValue(Date(timeIntervalSince1970: 100), forKey: "updatedAt")
            channel.setValue(true, forKey: "mlsEnabled")
            let inbox = NSEntityDescription.insertNewObject(forEntityName: "E2eeInboxEventDTO", into: context)
            inbox.setValue(self.user, forKey: "accountId"); inbox.setValue("team:project:parent", forKey: "scopeCid")
            inbox.setValue("00000000-0000-4000-8000-000000000001", forKey: "eventId")
            inbox.setValue(Date(timeIntervalSince1970: 100), forKey: "createdAt")
            inbox.setValue(Data(#"{"event_id":"00000000-0000-4000-8000-000000000001","created_at":"1970-01-01T00:01:40Z","type":"future_event","data":{}}"#.utf8), forKey: "rawEnvelope")
            try context.save(); context.reset()
        }
        try coordinator.remove(store)
        let db = try database(.onDisk(databaseFileURL: file))
        try db.writeAndWait { session in
            let channel = try XCTUnwrap(session.channel(cid: try ChannelId(cid: "topic:project:legacy")))
            XCTAssertNil(channel.e2eeGroupId); XCTAssertEqual(channel.mlsGroupCid, "team:project:parent")
            XCTAssertEqual(channel.createdAt.bridgeDate.timeIntervalSince1970, 100)
            XCTAssertTrue(channel.mlsEnabled)
            channel.e2eeGroupId = channel.cid
        }
        XCTAssertEqual(try E2eeDurableInboxStore(database: db).loadPendingEvents(accountId: user, scopeCid: "team:project:parent").map(\.eventId), ["00000000-0000-4000-8000-000000000001"])
        for store in db.persistentStoreCoordinator.persistentStores { try db.persistentStoreCoordinator.remove(store) }
        let reopened = try database(.onDisk(databaseFileURL: file))
        try reopened.writeAndWait { session in
            XCTAssertEqual(session.channel(cid: try ChannelId(cid: "topic:project:legacy"))?.mlsGroupCid, "topic:project:legacy")
        }
    }

    func testDoubleInviteEvictedGroupAcceptsReplacementWelcomeAndDecryptsMessages() throws {
        let cid = "team:project:double-invite-evict", id = try ChannelId(cid: cid), peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        let stamps = (0...4).map { formatter.string(from: Date().addingTimeInterval(Double($0) - 120)) }
        var commit2Envelope: [String: Any] = [:]
        var welcome2Envelope: [String: Any] = [:]
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, firstWelcome, firstTree) = try peer.welcome(client, user: self.user, at: stamps[0])
            _ = try client.joinWithWelcome(cid: cid, welcome: firstWelcome, ratchetTree: firstTree, expectedEpoch: 1)
            let secondKp = try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
            let readd = try peer.group.commitMemberAddWithRemovals(
                provider: peer.provider, sender: peer.identity, removeUserIds: [self.user], addMembers: [secondKp]
            )
            try peer.group.mergePendingCommit(provider: peer.provider)
            try peer.group.saveState(provider: peer.provider)
            let secondWelcome = try XCTUnwrap(readd.welcome)
            let secondTree = peer.group.exportRatchetTree()
            commit2Envelope = [
                "event_id": "00000000-0000-4000-8000-000000000021",
                "created_at": stamps[1],
                "type": "protocol",
                "data": [
                    "type": "commit",
                    "epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": stamps[1],
                    "commit": readd.commit.base64EncodedString()
                ]
            ]
            welcome2Envelope = [
                "event_id": "00000000-0000-4000-8000-000000000022",
                "created_at": stamps[2],
                "type": "protocol",
                "data": [
                    "type": "welcome",
                    "epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": stamps[2],
                    "target_user_ids": [self.user],
                    "target_device_ids": [try XCTUnwrap(client.currentDeviceId)],
                    "welcome": secondWelcome.base64EncodedString(),
                    "ratchet_tree": secondTree.toBytes().base64EncodedString()
                ]
            ]
        })
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        var membershipRow = row(cid)
        var membership = try XCTUnwrap(membershipRow["membership"] as? [String: Any])
        membership["created_at"] = stamps[0]
        membershipRow["membership"] = membership
        let channel = try payload([membershipRow]).channels[0]
        try persistInvitationAccount(in: f)
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = formatter.date(from: stamps[0])?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let messageId = "00000000-0000-4000-8000-000000000023"
        let message = try peer.message(messageId, at: stamps[3], text: "owner after second invite")
        f.api.setEvents([commit2Envelope, welcome2Envelope, message], scope: cid)
        f.repo.loginTime = formatter.date(from: stamps[0])
        let inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.performE2eChannelSync(cid: id)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == messageId
                && !f.client.hasNonOperationalGroup(cid: cid)
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        XCTAssertTrue(try f.client.loadGroup(with: cid).isOperational())
        XCTAssertEqual(f.api.externalJoins, 0)
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: messageId, context: context)?.text, "owner after second invite")
        }
    }

    /// Reproduces tester `logbug009.zip` (build 214) & Bug 1:
    /// Bellboy persists `Welcome (epoch N)` and its companion `Add Commit (epoch N)` with the exact
    /// same server timestamp. When UUIDv4 tie-break orders `Welcome` before `Commit` (~50% chance),
    /// `Welcome` joins epoch N and the immediately following companion `Commit (epoch N)` previously
    /// threw `invalidCommit("target epoch is already active without a prior proof")`, permanently
    /// setting `scope_blocked = true` and dropping subsequent realtime and sync messages.
    func testWelcomeFollowedBySameTimestampCompanionCommitDoesNotBlockScopeAndDecryptsMessages() throws {
        let cid = "team:project:welcome-companion-commit"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let joinTime = "2026-12-03T04:06:40.997Z"
        let firstMsgTime = "2026-12-03T04:06:41.500Z"
        let realtimeMsgTime = "2026-12-03T04:06:42.500Z"
        var welcomeEnvelope: [String: Any] = [:]
        var commitEnvelope: [String: Any] = [:]

        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let kp = try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
            let add = try peer.group.addMembers(provider: peer.provider, sender: peer.identity, newMembers: [kp])
            try peer.group.mergePendingCommit(provider: peer.provider)
            try peer.group.saveState(provider: peer.provider)
            let welcome = try XCTUnwrap(add.welcome)
            let tree = peer.group.exportRatchetTree()
            let targetEpoch = peer.group.epoch()
            // Exact same timestamp; Welcome UUID sorts lexicographically BEFORE Commit UUID (50% Bellboy case).
            welcomeEnvelope = [
                "event_id": "00000000-0000-4000-8000-000000000031",
                "created_at": joinTime,
                "type": "protocol",
                "data": [
                    "type": "welcome",
                    "epoch": targetEpoch,
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": joinTime,
                    "target_user_ids": [self.user],
                    "target_device_ids": [try XCTUnwrap(client.currentDeviceId)],
                    "welcome": welcome.base64EncodedString(),
                    "ratchet_tree": tree.toBytes().base64EncodedString()
                ]
            ]
            commitEnvelope = [
                "event_id": "00000000-0000-4000-8000-000000000032",
                "created_at": joinTime,
                "type": "protocol",
                "data": [
                    "type": "commit",
                    "epoch": targetEpoch,
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": joinTime,
                    "commit": add.commit.base64EncodedString()
                ]
            ]
        })
        try persistInvitationAccount(in: f)
        var membershipRow = row(cid)
        var membership = try XCTUnwrap(membershipRow["membership"] as? [String: Any])
        membership["created_at"] = joinTime
        membershipRow["membership"] = membership
        let channel = try payload([membershipRow]).channels[0]
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: channel, query: nil, cache: nil)
        }

        let syncMessageId = "00000000-0000-4000-8000-000000000033"
        let syncMessage = try peer.message(syncMessageId, at: firstMsgTime, text: "first sync after companion commit")
        f.api.setEvents([welcomeEnvelope, commitEnvelope, syncMessage], scope: cid)
        f.repo.loginTime = formatter.date(from: joinTime)
        let inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.performE2eChannelSync(cid: id)

        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == syncMessageId
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        try f.db.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            XCTAssertEqual(MessageDecryptDTO.load(messageId: syncMessageId, context: context)?.text, "first sync after companion commit")
        }
        XCTAssertEqual(f.api.externalJoins, 0)

        // Realtime message arriving right after Welcome + companion Commit must also decrypt cleanly (not blocked).
        let realtimeId = "00000000-0000-4000-8000-000000000034"
        let realtimeMsg = try peer.message(realtimeId, at: realtimeMsgTime, text: "realtime after companion commit")
        try injectSocket(realtimeMsg, into: f)
        awaitState(f) { self.hasPlaintext(f, id: realtimeId, text: "realtime after companion commit") }
        XCTAssertTrue(hasPlaintext(f, id: realtimeId, text: "realtime after companion commit"))
    }

    /// Negative control for companion Welcome Commit:
    /// A foreign Commit at the active epoch with a DIFFERENT server timestamp than the Welcome
    /// must NOT be silently superseded and must still fail/block durable sync.
    func testForeignSameEpochCommitWithDifferentTimestampStillBlocksScope() throws {
        let cid = "team:project:foreign-same-epoch-commit"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let joinTime = "2026-12-03T04:06:40.997Z"
        let differentTime = "2026-12-03T04:06:45.000Z"
        var welcomeEnvelope: [String: Any] = [:]
        var rogueCommitEnvelope: [String: Any] = [:]

        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let kp = try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
            let add = try peer.group.addMembers(provider: peer.provider, sender: peer.identity, newMembers: [kp])
            try peer.group.mergePendingCommit(provider: peer.provider)
            try peer.group.saveState(provider: peer.provider)
            let welcome = try XCTUnwrap(add.welcome)
            let tree = peer.group.exportRatchetTree()
            welcomeEnvelope = [
                "event_id": "00000000-0000-4000-8000-000000000041",
                "created_at": joinTime,
                "type": "protocol",
                "data": [
                    "type": "welcome",
                    "epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": joinTime,
                    "target_user_ids": [self.user],
                    "target_device_ids": [try XCTUnwrap(client.currentDeviceId)],
                    "welcome": welcome.base64EncodedString(),
                    "ratchet_tree": tree.toBytes().base64EncodedString()
                ]
            ]
            rogueCommitEnvelope = [
                "event_id": "00000000-0000-4000-8000-000000000042",
                "created_at": differentTime,
                "type": "protocol",
                "data": [
                    "type": "commit",
                    "epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": differentTime,
                    "commit": add.commit.base64EncodedString()
                ]
            ]
        })
        try persistInvitationAccount(in: f)
        var membershipRow = row(cid)
        var membership = try XCTUnwrap(membershipRow["membership"] as? [String: Any])
        membership["created_at"] = joinTime
        membershipRow["membership"] = membership
        let channel = try payload([membershipRow]).channels[0]
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: channel, query: nil, cache: nil)
        }

        f.api.setEvents([welcomeEnvelope, rogueCommitEnvelope], scope: cid)
        f.repo.loginTime = formatter.date(from: joinTime)
        let inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.performE2eChannelSync(cid: id)

        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == "00000000-0000-4000-8000-000000000041"
        }
        // Give durable drain time to attempt the rogue commit and confirm it did NOT advance past it.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(try inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId, "00000000-0000-4000-8000-000000000041")
    }

    /// Reproduces tester `logbug007.zip` (`ios-007` stored_message_mismatch):
    /// A stale empty FetchCache entry for a newly saved MessageDTO caused `MessageDTO.load(id:context:)`
    /// on `e2eReadContext` to return `nil`, triggering `mls_realtime_receive reason=stored_message_mismatch`
    /// and leaving the realtime message permanently stuck as encrypted.
    func testRealtimeDecryptIgnoresStaleEmptyFetchCacheAndDecryptsMessage() throws {
        let cid = "team:project:realtime-fetch-cache-race"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-03T03:47:17.000Z"
        let msgTime = "2026-12-03T03:47:36.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-03T03:47:17Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }

        let msgId = "00000000-0000-4000-8000-000000000051"
        let msg = try peer.message(msgId, at: msgTime, text: "ios-007 realtime text")
        let messagePayload = try XCTUnwrap(msg["data"] as? [String: Any])
        let wireBytes = try JSONSerialization.data(withJSONObject: [
            "type": "message.new",
            "cid": cid,
            "message": messagePayload,
            "user": ["id": "fixture-peer", "project_id": "project"],
            "created_at": msgTime
        ])
        let received = try EventDecoder().decode(from: wireBytes)
        let messageEventDTO = try XCTUnwrap(received as? MessageNewEventDTO)

        var domainEvent: Event?
        let writer = f.db.newBackgroundContext()
        try writer.performAndWait {
            try writer.saveEvent(payload: messageEventDTO.payload)
            // Simulate DatabaseContainer.write clearing FetchCache before save(), followed by a
            // concurrent read before writableContext.save() commits — caching empty `[]`.
            FetchCache.clear()
            f.db.viewContext.performAndWait {
                XCTAssertNil(MessageDTO.load(id: msgId, context: f.db.viewContext))
            }
            try writer.save()
            domainEvent = messageEventDTO.toDomainEvent(session: writer)
        }
        let messageEvent = try XCTUnwrap(domainEvent as? MessageNewEvent)
        f.repo.eventsController(EventsController(notificationCenter: f.center), didReceiveEvent: messageEvent)

        awaitState(f) { self.hasPlaintext(f, id: msgId, text: "ios-007 realtime text") }
        XCTAssertTrue(hasPlaintext(f, id: msgId, text: "ios-007 realtime text"))
    }

    /// Bug 1 (`LOR-E2EE-REJOIN-FIRST-MESSAGE`) repeated same-CID Leave -> reinvite -> Accept
    /// across two full cycles with same-timestamp Welcome + companion Commit, WS+sync duplicate
    /// delivery of the first peer message during activation, and immediate outgoing send from A
    /// decrypted by peer B.
    func testRepeatedSameCidRejoinWithCompanionCommitDecryptsFirstPeerMessageAndSendsImmediately() throws {
        let cid = "team:project:repeated-rejoin-bug1"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let round1JoinAt = "2026-12-03T04:05:00.100Z"
        let round1MsgAt = "2026-12-03T04:05:01.000Z"
        let round2JoinAt = "2026-12-03T04:06:40.997Z"
        let round2FirstAt = "2026-12-03T04:06:41.200Z"
        let round2ControlAt = "2026-12-03T04:06:42.000Z"

        var round1Welcome: [String: Any] = [:]
        var round1Commit: [String: Any] = [:]
        var kp2Bytes = Data()
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let kp1 = try KeyPackage.fromBytes(data: XCTUnwrap(client.getKeyPackage()))
            kp2Bytes = try XCTUnwrap(client.getKeyPackage())
            let add1 = try peer.group.addMembers(provider: peer.provider, sender: peer.identity, newMembers: [kp1])
            try peer.group.mergePendingCommit(provider: peer.provider)
            try peer.group.saveState(provider: peer.provider)
            let w1 = try XCTUnwrap(add1.welcome)
            let t1 = peer.group.exportRatchetTree()
            round1Welcome = [
                "event_id": "00000000-0000-4000-8000-000000000061",
                "created_at": round1JoinAt,
                "type": "protocol",
                "data": [
                    "type": "welcome",
                    "epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": round1JoinAt,
                    "target_user_ids": [self.user],
                    "target_device_ids": [try XCTUnwrap(client.currentDeviceId)],
                    "welcome": w1.base64EncodedString(),
                    "ratchet_tree": t1.toBytes().base64EncodedString()
                ]
            ]
            round1Commit = [
                "event_id": "00000000-0000-4000-8000-000000000062",
                "created_at": round1JoinAt,
                "type": "protocol",
                "data": [
                    "type": "commit",
                    "epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "created_at": round1JoinAt,
                    "commit": add1.commit.base64EncodedString()
                ]
            ]
        })
        try persistInvitationAccount(in: f)
        var membershipRow = row(cid)
        var membership = try XCTUnwrap(membershipRow["membership"] as? [String: Any])
        membership["created_at"] = round1JoinAt
        membershipRow["membership"] = membership
        let channel1 = try payload([membershipRow]).channels[0]
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: channel1, query: nil, cache: nil)
        }

        // Round 1: Welcome + companion Commit + first peer message delivered over both WS and sync.
        let r1MsgId = "00000000-0000-4000-8000-000000000063"
        let r1Msg = try peer.message(r1MsgId, at: round1MsgAt, text: "round1 first peer")
        try injectSocket(r1Msg, into: f)
        f.api.setEvents([round1Welcome, round1Commit, r1Msg], scope: cid)
        f.repo.loginTime = formatter.date(from: round1JoinAt)
        let inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.performE2eChannelSync(cid: id)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == r1MsgId
                && self.hasPlaintext(f, id: r1MsgId, text: "round1 first peer")
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), 1)
        // Verify A can immediately encrypt via E2eRepository & peer B decrypts round 1 outgoing message.
        let (r1OutCipher, r1OutEpoch) = try f.repo.encryptedMessage(
            E2ePayload(text: "round1 from A", attachments: [], stickerUrl: nil),
            in: id
        )
        XCTAssertEqual(r1OutEpoch, 1)
        let r1OutProcessed = try peer.group.processMessage(provider: peer.provider, msg: Data(r1OutCipher))
        try peer.group.saveState(provider: peer.provider)
        let r1OutDecoded = try JSONDecoder.default.decode(E2ePayload.self, from: XCTUnwrap(r1OutProcessed.content))
        XCTAssertEqual(r1OutDecoded.text, "round1 from A")

        // Leave: A deletes local group (self-leave) via E2eRepository, Owner removes A and re-invites A on SAME CID.
        try f.repo.deleteGroup(cid: cid)
        let kp2 = try KeyPackage.fromBytes(data: kp2Bytes)
        let readd = try peer.group.commitMemberAddWithRemovals(
            provider: peer.provider,
            sender: peer.identity,
            removeUserIds: [user],
            addMembers: [kp2]
        )
        try peer.group.mergePendingCommit(provider: peer.provider)
        try peer.group.saveState(provider: peer.provider)
        let w2 = try XCTUnwrap(readd.welcome)
        let t2 = peer.group.exportRatchetTree()
        let round2Epoch = peer.group.epoch()
        let round2Welcome: [String: Any] = [
            "event_id": "00000000-0000-4000-8000-000000000071",
            "created_at": round2JoinAt,
            "type": "protocol",
            "data": [
                "type": "welcome",
                "epoch": round2Epoch,
                "group_generation": 0,
                "user": ["id": "fixture-peer", "project_id": "project"],
                "created_at": round2JoinAt,
                "target_user_ids": [user],
                "target_device_ids": [try XCTUnwrap(f.client.currentDeviceId)],
                "welcome": w2.base64EncodedString(),
                "ratchet_tree": t2.toBytes().base64EncodedString()
            ]
        ]
        let round2Commit: [String: Any] = [
            "event_id": "00000000-0000-4000-8000-000000000072",
            "created_at": round2JoinAt,
            "type": "protocol",
            "data": [
                "type": "commit",
                "epoch": round2Epoch,
                "group_generation": 0,
                "user": ["id": "fixture-peer", "project_id": "project"],
                "created_at": round2JoinAt,
                "commit": readd.commit.base64EncodedString()
            ]
        ]

        // Round 2: B sends first message while A has NOT activated provider yet (injected via WS + also in sync).
        let r2FirstId = "00000000-0000-4000-8000-000000000073"
        let r2First = try peer.message(r2FirstId, at: round2FirstAt, text: "round2 first peer during activation")
        try injectSocket(r2First, into: f)

        // Now A accepts and syncs round 2 Welcome + same-timestamp companion Commit + first peer message.
        f.api.setEvents([round2Welcome, round2Commit, r2First], scope: cid)
        f.repo.performE2eChannelSync(cid: id)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == r2FirstId
                && self.hasPlaintext(f, id: r2FirstId, text: "round2 first peer during activation")
        }
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), round2Epoch)
        XCTAssertTrue(hasPlaintext(f, id: r2FirstId, text: "round2 first peer during activation"))
        XCTAssertEqual(f.api.externalJoins, 0)

        // Control realtime message on round 2 must also decrypt cleanly (scope not blocked).
        let r2ControlId = "00000000-0000-4000-8000-000000000074"
        let r2Control = try peer.message(r2ControlId, at: round2ControlAt, text: "round2 control peer")
        try injectSocket(r2Control, into: f)
        awaitState(f) { self.hasPlaintext(f, id: r2ControlId, text: "round2 control peer") }

        // Outgoing message from A immediately after round 2 rejoin must decrypt on peer B.
        let (r2OutCipher, r2OutEpoch) = try f.repo.encryptedMessage(
            E2ePayload(text: "round2 from A", attachments: [], stickerUrl: nil),
            in: id
        )
        XCTAssertEqual(r2OutEpoch, Int(round2Epoch))
        let r2OutProcessed = try peer.group.processMessage(provider: peer.provider, msg: Data(r2OutCipher))
        try peer.group.saveState(provider: peer.provider)
        let r2OutDecoded = try JSONDecoder.default.decode(E2ePayload.self, from: XCTUnwrap(r2OutProcessed.content))
        XCTAssertEqual(r2OutDecoded.text, "round2 from A")

        // Verify zero duplicate rows for WS+sync delivered first peer message.
        var r2RowCount = 0
        f.db.backgroundReadOnlyContext.performAndWait {
            let req = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
            req.predicate = NSPredicate(format: "id == %@", r2FirstId)
            r2RowCount = (try? f.db.backgroundReadOnlyContext.count(for: req)) ?? -1
        }
        XCTAssertEqual(r2RowCount, 1)
    }

    func testInvitationListErmisClientAcceptExternalJoinCompletesBeforeHeldOldDiscovery() throws {
        try assertInvitationListErmisClientAccept(earlyWebSocketBeforeHttp200: false)
    }

    func testInvitationListErmisClientAcceptEarlyWebSocketBeforeHttp200CompletesWithoutDuplicateDiscovery() throws {
        try assertInvitationListErmisClientAccept(earlyWebSocketBeforeHttp200: true)
    }

    private func assertInvitationListErmisClientAccept(earlyWebSocketBeforeHttp200: Bool) throws {
        let head = "team:project:held-first-login"
        let old = [head, "team:project:queued-first-login"]
        let scope = "team:project:foreground-invite-list"
        let cid = try ChannelId(cid: scope)
        let peer = try Peer(scope)
        let f = try fixture(rows: old.map { row($0) }, groups: old)
        try persistInvitationAccount(in: f)
        let pending = try payload([row(scope, role: "pending")]).channels[0]
        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: pending, query: nil, cache: nil)
        }
        let info = try peer.group.exportGroupInfo(provider: peer.provider, sender: peer.identity, withRatchetTree: true)
        f.api.groupInfo = [
            "channel": row(scope)["channel"] ?? [:],
            "group_info": info.base64EncodedString(),
            "epoch": peer.group.epoch(),
            "hash": SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined(),
            "is_stale": false,
            "group_generation": 0,
            "external_join_prerequisite": ["reason": "active_member_recovery"]
        ]
        f.api.onSubmission = { body in
            let encoded = try XCTUnwrap(body["commit"] as? String)
            let commit = try XCTUnwrap(Data(base64Encoded: encoded))
            _ = try peer.group.processMessage(provider: peer.provider, msg: commit)
            try peer.group.saveState(provider: peer.provider)
            let commitTime = "2026-11-19T00:00:01Z"
            let commitEvent: [String: Any] = [
                "event_id": f.api.commitEventId,
                "created_at": commitTime,
                "type": "protocol",
                "data": [
                    "type": "external_commit",
                    "epoch": body["epoch"] ?? 1,
                    "created_at": commitTime,
                    "group_generation": 0,
                    "commit": encoded,
                    "device_id": try XCTUnwrap(f.client.currentDeviceId),
                    "user": ["id": self.user, "project_id": "project"]
                ]
            ]
            f.api.setEvents([commitEvent], scope: scope)
        }
        f.api.acceptedMembership = row(scope)
        f.api.holdScope = head
        f.api.holdAccept = earlyWebSocketBeforeHttp200
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }

        // Exercise the exact Invitation list call path: InvitedChannelListViewController ->
        // ChannelListController.acceptInvite -> ErmisClient.acceptInvite(cid:).
        var config = ErmisClientConfig(
            apiKeyString: "fixture-key",
            endpointEnviroment: .init(baseURL: try XCTUnwrap(URL(string: "https://example.invalid"))),
            isErmis: false
        )
        config.localStorageScope = .inMemory
        var env = ErmisClient.Environment()
        env.backgroundTaskSchedulerBuilder = { nil }
        env.databaseContainerBuilder = { _, _, _, _, _, _ in f.db }
        env.apiClientBuilder = { _, _, _, _, _ in f.api }
        env.notificationCenterBuilder = { _ in f.center }
        env.e2eRepositoryBuilder = { _, _, _, _ in f.repo }
        let ermisClient = ErmisClient(
            config: config,
            clientId: "fixture-client",
            projectId: "project",
            rootProjectId: "project",
            chainId: 1,
            environment: env,
            notificationTokenProvider: DefaultNotificationTokenProvider(),
            factory: ErmisClientFactory(config: config, environment: env)
        )

        let accepted = expectation(description: "ErmisClient.acceptInvite HTTP completes")
        ermisClient.acceptInvite(cid: cid) { error in
            XCTAssertNil(error)
            accepted.fulfill()
        }

        if earlyWebSocketBeforeHttp200 {
            awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.acceptReply != nil }
            f.center.process(E2eeInviteAcceptedSignalEvent(cid: cid, targetUserId: user, topicCids: []))
        } else {
            wait(for: [accepted], timeout: 5)
        }

        awaitState(f) { f.repo.readiness(for: cid) == .ready }
        XCTAssertTrue(f.client.isGroupLoaded(cid: scope))
        // Old CID discovery MUST still be held when the accepted invitation reaches Ready.
        f.api.lock.lock(); let wasStillHeld = f.api.scopeReply != nil; f.api.lock.unlock()
        XCTAssertTrue(wasStillHeld, "Accepted invitation must finish before unrelated held discovery releases")

        if earlyWebSocketBeforeHttp200 {
            f.api.lock.lock(); let finishAccept = f.api.acceptReply; f.api.acceptReply = nil; f.api.lock.unlock()
            try XCTUnwrap(finishAccept)()
            wait(for: [accepted], timeout: 5)
        }

        // First peer message must decrypt while old discovery is still held.
        let firstId = "00000000-0000-4000-8000-000000000091"
        let firstText = "invitation list peer message before barrier release"
        let first = try peer.message(firstId, at: "2026-11-19T00:00:05Z", text: firstText)
        try injectSocket(first, into: f)
        awaitState(f) { self.hasPlaintext(f, id: firstId, text: firstText) }
        XCTAssertTrue(hasPlaintext(f, id: firstId, text: firstText))
        XCTAssertEqual(f.api.discovered[scope], 1, "Must not trigger duplicate generation discovery")
        XCTAssertEqual(f.api.externalJoins, 1)

        // Release old discovery barrier and confirm old groups finish cleanly.
        releaseHead(f)
        awaitState(f) { old.allSatisfy { raw in
            (try? ChannelId(cid: raw)).map { f.repo.readiness(for: $0) == .ready } ?? false
        } }
        XCTAssertEqual(f.api.discovered, Dictionary(uniqueKeysWithValues: (old + [scope]).map { ($0, 1) }))
    }

    // MARK: - ios-011: Realtime & Offline Spam Ratchet Protection Regressions

    /// Reproduces `ios-011` (online realtime spam with a dropped/delayed WS frame):
    /// When Web spams 20 consecutive messages (`msg_seq = 1...20`) and a single WS frame
    /// (`msg_seq = 2`, OpenMLS generation 1) is lost on ephemeral delivery while `msg_seq = 3...20`
    /// arrive over WS, decrypting `3...20` immediately advances the sender ratchet >10 generations
    /// (`out_of_order_tolerance = 10`) and permanently destroys `#2`'s key (`error=crypto`).
    /// Detecting the `msg_seq` gap must defer WS decryption and let ordered `scope_sync` decrypt
    /// all 20 messages cleanly with zero repair issues.
    func testRealtimeSpamWithMsgSeqGapDefersAndSyncsWithoutDestroyingRatchetKey() throws {
        let cid = "team:project:ios011-ws-gap"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = try XCTUnwrap(formatter.date(from: "2026-12-04T08:01:00.000Z"))

        var events: [[String: Any]] = []
        var ids: [String] = []
        for index in 1...20 {
            let msgId = String(format: "00000000-0000-4000-8000-%012d", 100 + index)
            let at = formatter.string(from: base.addingTimeInterval(Double(index) * 0.1))
            let event = try peer.message(msgId, at: at, text: "spam-\(index)", msgSeq: UInt64(index))
            events.append(event)
            ids.append(msgId)
        }
        f.api.events[cid] = events

        // First message arrives cleanly on realtime WS and anchors `msg_seq = 1`.
        try injectSocket(events[0], into: f)
        awaitState(f) { self.hasPlaintext(f, id: ids[0], text: "spam-1") }
        XCTAssertTrue(hasPlaintext(f, id: ids[0], text: "spam-1"))

        // Drop #2 (`msg_seq = 2`) on WS while #3...#20 (> out_of_order_tolerance=10) spam in!
        for idx in 2..<20 {
            try injectSocket(events[idx], into: f)
        }

        // Wait for gap-triggered (or fallback) sync + decrypt of all 20 messages.
        awaitState(f) {
            (0..<20).allSatisfy { idx in
                var text: String?
                let context = f.db.backgroundReadOnlyContext
                context.performAndWait {
                    text = MessageDecryptDTO.load(messageId: ids[idx], context: context)?.text
                }
                return text == "spam-\(idx + 1)"
            }
        }
        // Trigger an explicit follow-up sync as in LogBugIOS011 to prove #2 never fails with crypto error.
        let inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.performE2eChannelSync(cid: id)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == ids[19]
        }

        for idx in 0..<20 {
            var text: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                text = MessageDecryptDTO.load(messageId: ids[idx], context: f.db.backgroundReadOnlyContext)?.text
            }
            XCTAssertEqual(text, "spam-\(idx + 1)", "Message #\(idx + 1) must decrypt cleanly without ratchet eviction")
        }
        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs.map { "\($0.category):\($0.details ?? "")" })")
    }

    /// Reproduces `ios-011` (offline/reconnect sync racing live WS spam):
    /// Peer sends 15 messages while iOS is offline (`#1...#15`). On reconnect, `scope_sync` HTTP is
    /// in flight while live WS delivers `#16` (NOT included in the `/sync` snapshot). Without a
    /// sync-in-flight gate on `receiveStoredRealtimeApplication`, `#16` consumes the sender ratchet
    /// first, permanently destroying `#1...#5` (`out_of_order_tolerance = 10`, `error=crypto`).
    func testRealtimeSpamDuringInFlightReconnectSyncDoesNotDestroyMissedRatchetKeys() throws {
        let cid = "team:project:ios011-sync-race"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = try XCTUnwrap(formatter.date(from: "2026-12-04T08:01:00.000Z"))

        var events: [[String: Any]] = []
        var ids: [String] = []
        for index in 1...16 {
            let msgId = String(format: "00000000-0000-4000-8000-%012d", 200 + index)
            let at = formatter.string(from: base.addingTimeInterval(Double(index) * 0.1))
            let event = try peer.message(msgId, at: at, text: "offline-spam-\(index)", msgSeq: UInt64(index))
            events.append(event)
            ids.append(msgId)
        }
        // Server `/sync` snapshot holds missed offline messages #1...#15; #16 arrives live on WS!
        f.api.events[cid] = Array(events.prefix(15))
        f.api.holdSyncScope = cid
        f.repo.performE2eChannelSync(cid: id)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }

        // While `/sync` HTTP is in flight, live WS delivers #16 (15 generations ahead of #1!).
        try injectSocket(events[15], into: f)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        // Now release `/sync` HTTP response (#1...#15).
        f.api.lock.lock()
        let reply = f.api.syncReply
        f.api.syncReply = nil
        f.api.holdSyncScope = nil
        f.api.lock.unlock()
        reply?()

        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == ids[14]
                && self.hasPlaintext(f, id: ids[15], text: "offline-spam-16")
        }

        for idx in 0..<16 {
            var text: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                text = MessageDecryptDTO.load(messageId: ids[idx], context: f.db.backgroundReadOnlyContext)?.text
            }
            XCTAssertEqual(text, "offline-spam-\(idx + 1)", "Message #\(idx + 1) must decrypt cleanly")
        }
        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs.map { "\($0.category):\($0.details ?? "")" })")
    }

    /// Guards against gap-detection stalls/loops when the server itself has a permanent `msg_seq`
    /// hole (`1 -> 3` with no `2` on `/sync`, and `#3` only present via WS). After one `scope_sync`
    /// completes, `#3` must decrypt via `reDecryptPendingMessages`, advance the anchor to `3`, and
    /// let `#4` (`msg_seq = 4`) decrypt immediately on WS without requesting another sync.
    func testRealtimePermanentMsgSeqHoleRecoversViaSyncWithoutStalling() throws {
        let cid = "team:project:ios011-perm-hole"
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let id1 = "00000000-0000-4000-8000-000000000301"
        let id3 = "00000000-0000-4000-8000-000000000303"
        let id4 = "00000000-0000-4000-8000-000000000304"
        let ev1 = try peer.message(id1, at: "2026-12-04T08:01:01.000Z", text: "hole-1", msgSeq: 1)
        let ev3 = try peer.message(id3, at: "2026-12-04T08:01:03.000Z", text: "hole-3", msgSeq: 3)
        let ev4 = try peer.message(id4, at: "2026-12-04T08:01:04.000Z", text: "hole-4", msgSeq: 4)

        // Server `/sync` only has `#1` (no `#2`, and `#3` hasn't landed in `/sync` yet).
        f.api.events[cid] = [ev1]

        try injectSocket(ev1, into: f)
        awaitState(f) { self.hasPlaintext(f, id: id1, text: "hole-1") }
        XCTAssertTrue(hasPlaintext(f, id: id1, text: "hole-1"))

        // `#3` triggers a single gap sync; once sync finishes, `#3` must decrypt via pending re-decrypt.
        try injectSocket(ev3, into: f)
        awaitState(f) { self.hasPlaintext(f, id: id3, text: "hole-3") }
        XCTAssertTrue(hasPlaintext(f, id: id3, text: "hole-3"))
        let syncsAfterHole = f.api.synced.count
        XCTAssertEqual(syncsAfterHole, 1, "Permanent msg_seq hole must reconcile in exactly one sync without looping")

        // `#4` is contiguous with `#3` (`msg_seq = 4`), so it decrypts directly on WS with 0 extra syncs.
        try injectSocket(ev4, into: f)
        awaitState(f) { self.hasPlaintext(f, id: id4, text: "hole-4") }
        XCTAssertTrue(hasPlaintext(f, id: id4, text: "hole-4"))
        XCTAssertEqual(f.api.synced.count, syncsAfterHole)
        XCTAssertTrue(repairIssues(in: f, scopeCid: cid).isEmpty)
    }

    /// Verifies `durableOwnPlaintext` bypasses stale `FetchCache` objectIDs and refreshes
    /// `e2eReadContext`, avoiding false `TooDistantInThePast` (`error=crypto`) replays.
    func testDurableOwnPlaintextBypassesStaleFetchCacheAndRefreshesReadContext() throws {
        let cid = "team:project:ios011-stale-cache"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let msgId = "00000000-0000-4000-8000-000000000401"
        let ev1 = try peer.message(msgId, at: "2026-12-04T08:01:01.000Z", text: "cached-1", msgSeq: 1)
        try injectSocket(ev1, into: f)
        awaitState(f) { self.hasPlaintext(f, id: msgId, text: "cached-1") }

        var ciphertext: Data?
        // Populate FetchCache with the initial MessageDTO objectID.
        f.db.viewContext.performAndWait {
            ciphertext = MessageDTO.load(id: msgId, context: f.db.viewContext)?.encryptedData
        }
        let rawCiphertext = try XCTUnwrap(ciphertext)

        // Replace MessageDTO on a separate writer context without clearing FetchCache so
        // `MessageDTO.load` hits a stale deleted objectID and returns nil.
        let writer = f.db.newBackgroundContext()
        try writer.performAndWait {
            let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
            request.predicate = NSPredicate(format: "id == %@", msgId)
            let old = try XCTUnwrap(try writer.fetch(request).first)
            let decrypted = try XCTUnwrap(old.decryptedMessage)
            let replacement = MessageDTO(context: writer)
            replacement.id = old.id
            replacement.cid = old.cid
            replacement.text = old.text
            replacement.channel = old.channel
            replacement.user = old.user
            replacement.createdAt = old.createdAt
            replacement.updatedAt = old.updatedAt
            replacement.type = old.type
            replacement.encryptedData = old.encryptedData
            replacement.mlsEpoch = old.mlsEpoch
            replacement.mlsGroupGeneration = old.mlsGroupGeneration
            replacement.latestReactions = []
            replacement.ownReactions = []
            replacement.reactionScores = [:]
            replacement.reactionCounts = [:]
            replacement.mentionedUserIds = []
            replacement.isSilent = false
            replacement.mentionedAll = false
            replacement.decryptedMessage = decrypted
            decrypted.message = replacement
            old.decryptedMessage = nil
            writer.delete(old)
            try writer.save()
        }

        // Confirm MessageDTO.load (via FetchCache) misses, while durableOwnPlaintext succeeds!
        var cachedLoad: MessageDTO?
        f.db.viewContext.performAndWait {
            cachedLoad = MessageDTO.load(id: msgId, context: f.db.viewContext)
        }
        XCTAssertNil(cachedLoad, "Precondition: stale FetchCache entry should cause MessageDTO.load to miss")
        let recovered = f.repo.durableOwnPlaintext(messageId: msgId, ciphertext: rawCiphertext, cid: id)
        XCTAssertEqual(recovered?.text, "cached-1")
    }

    /// Reproduces the live 500-message soak finding (`SOAK_R08_07`): when Bellboy delivers a slim
    /// `notification.message_new` (`encryptedData == nil`, `type == "regular"`, `msg_seq == 2`)
    /// without `mls_ciphertext`, it must NOT advance the realtime `msg_seq` anchor, and once
    /// `scope_sync` decrypts `#2`, `persistProcessedApplicationMessage` must backfill
    /// `MessageDTO.encryptedData` and link `MessageDTO.decryptedMessage` with 0 repair issues.
    func testSlimNotificationWithoutCiphertextDoesNotMaskMsgSeqGapAndBackfillsEncryptedData() throws {
        let cid = "team:project:ios011-slim-notif"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = try XCTUnwrap(formatter.date(from: "2026-12-04T08:01:00.000Z"))

        var events: [[String: Any]] = []
        var ids: [String] = []
        for index in 1...20 {
            let msgId = String(format: "00000000-0000-4000-8000-%012d", 500 + index)
            let at = formatter.string(from: base.addingTimeInterval(Double(index) * 0.1))
            let event = try peer.message(msgId, at: at, text: "slim-\(index)", msgSeq: UInt64(index))
            events.append(event)
            ids.append(msgId)
        }
        f.api.events[cid] = events

        // #1 arrives normally on realtime WS and anchors `msg_seq = 1`.
        try injectSocket(events[0], into: f)
        awaitState(f) { self.hasPlaintext(f, id: ids[0], text: "slim-1") }

        // #2 arrives ONLY as a slim projection without `mls_ciphertext` (`encryptedData == nil`).
        var slimMsg = try XCTUnwrap(events[1]["data"] as? [String: Any])
        slimMsg.removeValue(forKey: "mls_ciphertext")
        slimMsg["text"] = ""
        let slimEvent: [String: Any] = [
            "type": "message.new",
            "cid": cid,
            "message": slimMsg,
            "user": ["id": "fixture-peer", "project_id": "project"],
            "created_at": events[1]["created_at"] ?? ""
        ]
        let slimReceived = try EventDecoder().decode(from: JSONSerialization.data(withJSONObject: slimEvent))
        let processedSlim = expectation(description: "slim message persisted")
        f.center.process(slimReceived) { processedSlim.fulfill() }
        wait(for: [processedSlim], timeout: 5)

        // #3...#20 spam in with full ciphertext — #3 must see `3 > 1 + 1` (NOT masked by slim #2!).
        for idx in 2..<20 {
            try injectSocket(events[idx], into: f)
        }

        awaitState(f) {
            var ok = true
            f.db.backgroundReadOnlyContext.performAndWait {
                f.db.backgroundReadOnlyContext.refreshAllObjects()
                for idx in 0..<20 {
                    guard let row = MessageDTO.load(id: ids[idx], context: f.db.backgroundReadOnlyContext),
                          row.encryptedData != nil,
                          row.decryptedMessage?.text == "slim-\(idx + 1)" else {
                        ok = false
                        break
                    }
                }
            }
            return ok
        }

        // Follow-up sync must hit `durableOwnPlaintext` for all 20 messages with 0 repair issues!
        let inbox = E2eeDurableInboxStore(database: f.db)
        f.repo.performE2eChannelSync(cid: id)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == ids[19]
        }
        var linkedText: String?
        var hasCiphertext = false
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            let row = MessageDTO.load(id: ids[1], context: f.db.backgroundReadOnlyContext)
            linkedText = row?.decryptedMessage?.text
            hasCiphertext = row?.encryptedData != nil
        }
        XCTAssertEqual(linkedText, "slim-2")
        XCTAssertTrue(hasCiphertext, "persistProcessedApplicationMessage must backfill encryptedData on slim MessageDTO")
        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs)")
    }

    /// Slim `notification.message_new` rows can leave `MessageDTO.encryptedData == nil` even
    /// while `MessageDecryptDTO` holds the authenticated plaintext and `ciphertextHash`.
    /// When `durableOwnPlaintext` later checks that message with the authoritative ciphertext,
    /// it must verify `SHA256(ciphertext) == decrypted.ciphertextHash`, return the plaintext,
    /// backfill `MessageDTO.encryptedData`, and still reject mismatched ciphertexts.
    func testDurableOwnPlaintextMatchesHashAndBackfillsNullEncryptedData() throws {
        let cid = "team:project:fixture-null-enc-backfill"
        let id = try ChannelId(cid: cid)
        let f = try fixture(rows: [row(cid)], groups: [cid])
        let channelPayload = try payload([row(cid)]).channels[0]

        let msgId = UUID().uuidString.lowercased()
        let ciphertext = Data("authoritative-mls-ciphertext".utf8)
        let wrongCiphertext = Data("tampered-mls-ciphertext".utf8)
        let expectedHash = Data(SHA256.hash(data: ciphertext))
        let decryptedPayload = E2ePayload(text: "backfilled-slim-text", attachments: [], stickerUrl: nil)
        let slimEvent: [String: Any] = [
            "type": "message.new",
            "cid": cid,
            "message": [
                "id": msgId,
                "cid": cid,
                "type": "regular",
                "text": "",
                "user": ["id": self.user, "project_id": "project"],
                "created_at": "2026-12-04T08:01:00.000Z",
                "updated_at": "2026-12-04T08:01:00.000Z"
            ],
            "user": ["id": self.user, "project_id": "project"],
            "created_at": "2026-12-04T08:01:00.000Z"
        ]

        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: channelPayload, query: nil, cache: nil)
            _ = try session.saveMessageDecrypt(
                payload: decryptedPayload,
                messageId: msgId,
                ciphertextHash: expectedHash
            )
        }
        let slimReceived = try EventDecoder().decode(from: JSONSerialization.data(withJSONObject: slimEvent))
        let persisted = expectation(description: "slim message saved and linked to MessageDecryptDTO")
        f.center.process(slimReceived) { persisted.fulfill() }
        wait(for: [persisted], timeout: 5)

        // Confirm MessageDTO has encryptedData == nil yet is linked to decryptedMessage.
        var initialEnc: Data? = Data([1])
        var initialText: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            let row = MessageDTO.load(id: msgId, context: f.db.backgroundReadOnlyContext)
            initialEnc = row?.encryptedData
            initialText = row?.decryptedMessage?.text
        }
        XCTAssertNil(initialEnc)
        XCTAssertEqual(initialText, "backfilled-slim-text")

        // Mismatched ciphertext must NOT match even when `encryptedData == nil`.
        XCTAssertNil(f.repo.durableOwnPlaintext(messageId: msgId, ciphertext: wrongCiphertext, cid: id))

        // Authoritative ciphertext matches `ciphertextHash`, returns plaintext, and backfills `encryptedData`.
        let matched = f.repo.durableOwnPlaintext(messageId: msgId, ciphertext: ciphertext, cid: id)
        XCTAssertEqual(matched?.text, "backfilled-slim-text")

        var storedCiphertext: Data?
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            storedCiphertext = MessageDTO.load(id: msgId, context: f.db.backgroundReadOnlyContext)?.encryptedData
        }
        XCTAssertEqual(storedCiphertext, ciphertext)
    }

    /// Reproduces `SOAK_R02_04` (`94fc4890`): if a `MessageDTO` is saved/re-saved while a
    /// hash-verified `MessageDecryptDTO` already exists with `message == nil`, `saveMessage`
    /// must automatically relink `existingDecrypt.message = dto` (and never relink a mismatched hash).
    func testSaveMessageRelinksOrphanedHashVerifiedMessageDecryptDTO() throws {
        let cid = "team:project:ios011-relink-decrypt"
        let id = try ChannelId(cid: cid)
        let f = try fixture(rows: [row(cid)], groups: [cid])
        let channelPayload = try payload([row(cid)]).channels[0]

        let msgId = UUID().uuidString.lowercased()
        let ciphertext = Data("canonical-mls-bytes".utf8)
        let wrongCiphertext = Data("other-mls-bytes".utf8)
        let expectedHash = Data(SHA256.hash(data: ciphertext))
        let decryptedPayload = E2ePayload(text: "relinked-plaintext", attachments: [], stickerUrl: nil)

        try f.db.writeAndWait { session in
            _ = try session.saveChannel(payload: channelPayload, query: nil, cache: nil)
            let decrypt = try session.saveMessageDecrypt(
                payload: decryptedPayload,
                messageId: msgId,
                ciphertextHash: expectedHash
            )
            decrypt.message = nil
        }

        // Mismatched ciphertext must NOT relink the orphaned MessageDecryptDTO.
        let wrongEvent: [String: Any] = [
            "type": "message.new",
            "cid": cid,
            "message": [
                "id": msgId,
                "cid": cid,
                "type": "regular",
                "text": "",
                "mls_ciphertext": wrongCiphertext.base64EncodedString(),
                "mls_epoch": 1,
                "user": ["id": "fixture-peer", "project_id": "project"],
                "created_at": "2026-12-04T08:01:00.000Z",
                "updated_at": "2026-12-04T08:01:00.000Z"
            ],
            "user": ["id": "fixture-peer", "project_id": "project"],
            "created_at": "2026-12-04T08:01:00.000Z"
        ]
        let wrongDecoded = try EventDecoder().decode(from: JSONSerialization.data(withJSONObject: wrongEvent))
        let p1 = expectation(description: "wrong ciphertext saved")
        f.center.process(wrongDecoded) { p1.fulfill() }
        wait(for: [p1], timeout: 5)

        var linkedAfterWrong: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            linkedAfterWrong = MessageDTO.load(id: msgId, context: f.db.backgroundReadOnlyContext)?.decryptedMessage?.text
        }
        XCTAssertNil(linkedAfterWrong)

        // Matching canonical ciphertext MUST relink `MessageDecryptDTO` immediately.
        let matchingEvent: [String: Any] = [
            "type": "message.new",
            "cid": cid,
            "message": [
                "id": msgId,
                "cid": cid,
                "type": "regular",
                "text": "",
                "mls_ciphertext": ciphertext.base64EncodedString(),
                "mls_epoch": 1,
                "user": ["id": "fixture-peer", "project_id": "project"],
                "created_at": "2026-12-04T08:01:00.000Z",
                "updated_at": "2026-12-04T08:01:00.000Z"
            ],
            "user": ["id": "fixture-peer", "project_id": "project"],
            "created_at": "2026-12-04T08:01:00.000Z"
        ]
        let matchingDecoded = try EventDecoder().decode(from: JSONSerialization.data(withJSONObject: matchingEvent))
        let p2 = expectation(description: "matching ciphertext saved")
        f.center.process(matchingDecoded) { p2.fulfill() }
        wait(for: [p2], timeout: 5)

        var linkedAfterMatch: String?
        f.db.backgroundReadOnlyContext.performAndWait {
            f.db.backgroundReadOnlyContext.refreshAllObjects()
            linkedAfterMatch = MessageDTO.load(id: msgId, context: f.db.backgroundReadOnlyContext)?.decryptedMessage?.text
        }
        XCTAssertEqual(linkedAfterMatch, "relinked-plaintext")
        _ = id
    }

    /// Reproduces `SOAK_R07_45` on Physical iPhone `225`: when `MessageDTO` already exists with
    /// `encryptedData == nil` (non-deleted stripped stub) at the instant `receiveStoredRealtimeApplication`
    /// runs for `#2`, it hits `stored_message_mismatch` with `rowWasMissing == false`. It MUST
    /// still halt the sender ratchet (`markRealtimeScopeDeferred(..., gap: true)`) and trigger
    /// `performE2eChannelSync` so `#3..#20` (>10 `out_of_order_tolerance`) do NOT permanently evict `#2`'s key.
    func testStoredMessageMismatchWithNilCiphertextHaltsRatchetAndRecoversAll20Messages() throws {
        let cid = "team:project:ios011-stored-mismatch-ratchet"
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = try XCTUnwrap(formatter.date(from: "2026-12-04T08:01:00.000Z"))

        var events: [[String: Any]] = []
        var ids: [String] = []
        for index in 1...20 {
            let msgId = String(format: "00000000-0000-4000-8000-%012d", 900 + index)
            let at = formatter.string(from: base.addingTimeInterval(Double(index) * 0.1))
            let event = try peer.message(msgId, at: at, text: "mismatch-\(index)", msgSeq: UInt64(index))
            events.append(event)
            ids.append(msgId)
        }
        f.api.events[cid] = events

        // #1 decrypts normally and anchors msg_seq = 1.
        try injectSocket(events[0], into: f)
        awaitState(f) { self.hasPlaintext(f, id: ids[0], text: "mismatch-1") }

        // Pre-seed #2 as a non-deleted row with `encryptedData == nil` (as if NSE wrote a stripped stub),
        // then fire #2's realtime decrypt directly (mismatching `row.encryptedData == nil` vs real bytes).
        var strippedMsg = try XCTUnwrap(events[1]["data"] as? [String: Any])
        let realCiphertextBase64 = try XCTUnwrap(strippedMsg["mls_ciphertext"] as? String)
        let realCiphertext = try XCTUnwrap(Data(base64Encoded: realCiphertextBase64))
        strippedMsg.removeValue(forKey: "mls_ciphertext")
        strippedMsg["text"] = ""
        let strippedEvent: [String: Any] = [
            "type": "message.new",
            "cid": cid,
            "message": strippedMsg,
            "user": ["id": "fixture-peer", "project_id": "project"],
            "created_at": events[1]["created_at"] ?? ""
        ]
        let strippedDecoded = try EventDecoder().decode(from: JSONSerialization.data(withJSONObject: strippedEvent))
        let pStub = expectation(description: "stripped stub saved")
        f.center.process(strippedDecoded) { pStub.fulfill() }
        wait(for: [pStub], timeout: 5)

        // Dispatch a MessageNewEvent for #2 that carries the real ciphertext while the DB row still has nil,
        // followed immediately by #3...#20 over WS (> out_of_order_tolerance = 10).
        let msg2Payload = try JSONDecoder.default.decode(
            MessagePayload.self,
            from: JSONSerialization.data(withJSONObject: try XCTUnwrap(events[1]["data"]))
        )
        let id = try ChannelId(cid: cid)
        let author = ChatUser(
            id: "fixture-peer", projectId: "project", name: "Peer", imageURL: nil, phone: nil, email: nil,
            isOnline: false, isBanned: false, isFlaggedByCurrentUser: false, userRole: UserRole(rawValue: "user"),
            createdAt: nil, updatedAt: nil, deactivatedAt: nil, lastActiveAt: nil, teams: [], language: nil
        )
        let chatMsg2 = ChatMessage(
            id: ids[1], cid: id, text: "", encryptedData: realCiphertext, mlsEpoch: 1, mlsGroupGeneration: 0,
            oldTexts: nil, type: .regular, command: nil, createdAt: msg2Payload.createdAt, locallyCreatedAt: nil,
            updatedAt: msg2Payload.updatedAt, deletedAt: nil, arguments: nil, parentMessageId: nil, replyCount: 0,
            quotedMessageId: nil, quotedMessage: { nil }, forwardChannelId: nil, isBounced: false, isSilent: false,
            isShadowed: false, reactionScores: [:], reactionCounts: [:], author: { author }, mentionedUsers: { [] },
            mentionedAll: false, threadParticipants: { [] }, threadParticipantsCount: { 0 }, attachments: { [] },
            latestReplies: { [] }, localState: nil, isFlaggedByCurrentUser: false, latestReactions: { [] },
            currentUserReactions: { [] }, currentUserReactionsCount: { 0 }, isSentByCurrentUser: false,
            translations: nil, originalLanguage: nil, moderationDetails: nil, decryptedMessage: nil,
            readBy: { [] }, readByCount: { 0 }, underlyingContext: nil, textUpdatedAt: nil
        )
        let channelModel = try XCTUnwrap(f.db.backgroundReadOnlyContext.performAndWait {
            try? ChannelDTO.load(cid: id, context: f.db.backgroundReadOnlyContext)?.asModel()
        })
        f.repo.eventsController(
            EventsController(notificationCenter: f.center),
            didReceiveEvent: MessageNewEvent(
                user: author,
                message: chatMsg2,
                topicCids: [],
                channel: channelModel,
                createdAt: msg2Payload.createdAt,
                watcherCount: nil,
                unreadCount: nil,
                canonicalMessageSequence: 2
            )
        )
        for idx in 2..<20 {
            try injectSocket(events[idx], into: f)
        }

        awaitState(f) {
            var allOk = true
            f.db.backgroundReadOnlyContext.performAndWait {
                f.db.backgroundReadOnlyContext.refreshAllObjects()
                for idx in 0..<20 {
                    guard let row = MessageDTO.load(id: ids[idx], context: f.db.backgroundReadOnlyContext),
                          row.encryptedData != nil,
                          row.decryptedMessage?.text == "mismatch-\(idx + 1)" else {
                        allOk = false
                        break
                    }
                }
            }
            return allOk
        }

        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs)")
    }

    /// Reproduces the NotificationServiceExtension cross-process SQLite race:
    /// A stripped APNs `message.new` push (`mls_ciphertext` omitted, `mls_epoch: 1`, `last_event_seq: 99`)
    /// for an E2EE channel MUST NEVER write to `MessageDTO` (neither inserting a ciphertext-less stub
    /// nor clobbering an existing row's `encryptedData` / `standardEventSequence`), while still returning
    /// `PushNotificationContent(type: .message, ...)` so iOS renders the notification cleanly.
    func testRemoteNotificationHandlerSkipsDatabaseWriteForStrippedE2eePush() throws {
        let cid = "team:project:ios011-nse-no-write"
        let config = ErmisClientConfig(
            apiKeyString: "test-api-key",
            endpointEnviroment: .init(baseURL: URL(string: "https://nse-fixture.invalid")!),
            isErmis: false
        )
        let client = ErmisClient(config: config, token: nil, notificationTokenProvider: nil)
        let db = client.databaseContainer
        let channelPayload = try payload([row(cid)]).channels[0]
        let existingMsgId = UUID().uuidString.lowercased()
        let existingCiphertext = Data("existing-authoritative-ciphertext".utf8)
        let existingMsgPayload = try JSONDecoder.default.decode(
            MessagePayload.self,
            from: JSONSerialization.data(withJSONObject: [
                "id": existingMsgId,
                "cid": cid,
                "type": "regular",
                "text": "",
                "mls_ciphertext": existingCiphertext.base64EncodedString(),
                "mls_epoch": 1,
                "user": ["id": "peer-user", "project_id": "project", "name": "Peer User"],
                "created_at": "2026-12-04T08:01:00.000Z",
                "updated_at": "2026-12-04T08:01:00.000Z"
            ])
        )
        let channelId = try ChannelId(cid: cid)
        try db.writeAndWait { session in
            let ch = try session.saveChannel(payload: channelPayload, query: nil, cache: nil)
            _ = try session.saveMessage(payload: existingMsgPayload, channelDTO: ch, syncOwnReactions: false, cache: nil)
        }

        // 1. Brand-new stripped E2EE push (not yet in DB) -> must NOT insert a stub row.
        let newPushMsgId = UUID().uuidString.lowercased()
        let newPushJson = try String(
            data: JSONSerialization.data(withJSONObject: [
                "type": "message.new",
                "cid": cid,
                "last_event_seq": 99,
                "message": [
                    "id": newPushMsgId,
                    "cid": cid,
                    "type": "regular",
                    "text": "",
                    "mls_epoch": 1,
                    "last_event_seq": 99,
                    "user": ["id": "peer-user", "project_id": "project", "name": "Peer User"],
                    "created_at": "2026-12-04T08:02:00.000Z",
                    "updated_at": "2026-12-04T08:02:00.000Z"
                ],
                "user": ["id": "peer-user", "project_id": "project", "name": "Peer User"],
                "created_at": "2026-12-04T08:02:00.000Z"
            ]),
            encoding: .utf8
        )!
        let content1 = UNMutableNotificationContent()
        content1.userInfo = ["data": newPushJson]
        let handler1 = RemoteNotificationHandler(client: client, eventDecoder: EventDecoder(), content: content1)
        let exp1 = expectation(description: "NSE handled brand-new stripped E2EE push")
        var result1: PushNotificationContent?
        _ = handler1.handleNotification { res in
            result1 = res
            exp1.fulfill()
        }
        wait(for: [exp1], timeout: 5)
        XCTAssertEqual(result1?.type, .message)
        XCTAssertEqual(result1?.message?.id, newPushMsgId)
        XCTAssertEqual(result1?.message?.author.name, "Peer User")
        XCTAssertEqual(result1?.channel?.cid, channelId)

        var insertedStub: MessageDTO?
        db.backgroundReadOnlyContext.performAndWait {
            db.backgroundReadOnlyContext.refreshAllObjects()
            insertedStub = MessageDTO.load(id: newPushMsgId, context: db.backgroundReadOnlyContext)
        }
        XCTAssertNil(insertedStub, "NSE must NOT insert a stripped E2EE stub row into MessageDTO")

        // 2. Stripped E2EE push matching an existing row -> must preserve encryptedData & nil standardEventSequence.
        let dupPushJson = try String(
            data: JSONSerialization.data(withJSONObject: [
                "type": "message.new",
                "cid": cid,
                "last_event_seq": 100,
                "message": [
                    "id": existingMsgId,
                    "cid": cid,
                    "type": "regular",
                    "text": "",
                    "mls_epoch": 1,
                    "last_event_seq": 100,
                    "user": ["id": "peer-user", "project_id": "project", "name": "Peer User"],
                    "created_at": "2026-12-04T08:01:00.000Z",
                    "updated_at": "2026-12-04T08:01:00.000Z"
                ],
                "user": ["id": "peer-user", "project_id": "project", "name": "Peer User"],
                "created_at": "2026-12-04T08:01:00.000Z"
            ]),
            encoding: .utf8
        )!
        let content2 = UNMutableNotificationContent()
        content2.userInfo = ["data": dupPushJson]
        let handler2 = RemoteNotificationHandler(client: client, eventDecoder: EventDecoder(), content: content2)
        let exp2 = expectation(description: "NSE handled duplicate stripped E2EE push")
        _ = handler2.handleNotification { _ in exp2.fulfill() }
        wait(for: [exp2], timeout: 5)

        var preservedCiphertext: Data?
        var preservedStdSeq: String?
        db.backgroundReadOnlyContext.performAndWait {
            db.backgroundReadOnlyContext.refreshAllObjects()
            let existing = MessageDTO.load(id: existingMsgId, context: db.backgroundReadOnlyContext)
            preservedCiphertext = existing?.encryptedData
            preservedStdSeq = existing?.standardEventSequence
        }
        XCTAssertEqual(preservedCiphertext, existingCiphertext)
        XCTAssertNil(preservedStdSeq)
    }

    /// Reproduces `BUG-IOS-REALTIME-SKIP-BEFORE-SYNC-01` (cold launch during inventory bootstrap):
    /// `ConnectionStatusUpdated(.connected)` fires while `sessionProgress.isInventoryBootstrapDeferred`
    /// is true, so `performE2eSync` defers into `bootstrapQueue` (`isSyncing == false`). Live WS
    /// messages `#16...#20` arrive BEFORE `scope_sync` starts. The post-connect sync barrier MUST
    /// defer `#16...#20` without advancing OpenMLS's sender ratchet; once inventory finishes and
    /// `scope_sync` replays `#1...#15`, all 20 messages MUST decrypt with 0 repair issues.
    func testColdStartLiveWsBeforeDeferredFullSyncDoesNotAdvanceRatchetPastOfflineBacklog() throws {
        let cid = "team:project:ios-bug5-cold-start-defer"
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let rootPayload = try payload([row(cid)])
        let channel = rootPayload.channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = try XCTUnwrap(formatter.date(from: "2026-12-04T08:01:00.000Z"))
        var events: [[String: Any]] = []
        var ids: [String] = []
        for index in 1...20 {
            let msgId = String(format: "00000000-0000-4000-8000-%012d", 1100 + index)
            let at = formatter.string(from: base.addingTimeInterval(Double(index) * 0.1))
            let event = try peer.message(msgId, at: at, text: "cold-start-\(index)", msgSeq: UInt64(index))
            events.append(event)
            ids.append(msgId)
        }
        // Server `/sync` snapshot holds missed offline backlog #1...#15; #16...#20 arrive live on WS.
        f.api.events[cid] = Array(events.prefix(15))

        // Begin cold-start inventory bootstrap BEFORE WS connects so `performE2eSync` is deferred.
        let ticket = try XCTUnwrap(f.repo.beginSessionInventory())
        let connDone = expectation(description: "connected processed")
        f.center.process(ConnectionStatusUpdated(webSocketConnectionState: .connected(connectionId: "conn-cold-1"))) {
            connDone.fulfill()
        }
        wait(for: [connDone], timeout: 5)

        // Live WS delivers #16...#20 (>10 out_of_order_tolerance ahead of #1) BEFORE sync even starts!
        for idx in 15..<20 {
            try injectSocket(events[idx], into: f)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertFalse(
            hasPlaintext(f, id: ids[15], text: "cold-start-16"),
            "Live WS #16 must remain deferred until post-connect scope_sync completes"
        )

        // Finish inventory -> triggers deferred full sync -> durable inbox applies #1...#15 -> #16...#20 drain.
        f.repo.completeSessionInventory(ticket, roots: rootPayload, userId: user, projectId: "project", retry: {})

        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == ids[14]
                && self.hasPlaintext(f, id: ids[19], text: "cold-start-20")
        }

        for idx in 0..<20 {
            var text: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                text = MessageDecryptDTO.load(messageId: ids[idx], context: f.db.backgroundReadOnlyContext)?.text
            }
            XCTAssertEqual(text, "cold-start-\(idx + 1)", "Message #\(idx + 1) must decrypt cleanly")
        }
        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs.map { "\($0.category):\($0.details ?? "")" })")
    }

    /// Reproduces `BUG-IOS-REALTIME-SKIP-BEFORE-SYNC-01` across disconnect/reconnect with two topics
    /// sharing one parent MLS group: before disconnect, topic B receives `msg_seq = 1`. While offline,
    /// peer sends 15 messages to topic A (advancing the shared MLS ratchet by 15 generations). Upon
    /// reconnect, live WS delivers topic B `msg_seq = 2` (contiguous with topic B's pre-disconnect
    /// `msg_seq = 1`!) before post-connect `scope_sync` finishes. The connection-epoch barrier MUST
    /// defer topic B `msg_seq = 2` so all 15 topic A messages survive and decrypt cleanly.
    func testReconnectCrossTopicLiveWsDoesNotSkipSharedGroupRatchetBeforeSync() throws {
        let parentCid = "team:project:ios-bug5-parent"
        let topicACid = "topic:project:ios-bug5-topic-a"
        let topicBCid = "topic:project:ios-bug5-topic-b"
        let peer = try Peer(parentCid)
        let joinTime = "2026-12-04T08:00:00.000Z"

        let parentRow = row(parentCid)
        let topicARow: [String: Any] = [
            "channel": [
                "cid": topicACid, "id": "ios-bug5-topic-a", "type": "topic", "project_id": "project",
                "parent_cid": parentCid, "e2ee_group_id": parentCid, "mls_enabled": true, "mls_epoch": 1,
                "created_at": joinTime, "updated_at": joinTime
            ],
            "membership": ["user": ["id": user, "project_id": "project"], "channel_role": "member", "created_at": joinTime],
            "members": [["user": ["id": user, "project_id": "project"], "channel_role": "member", "created_at": joinTime]]
        ]
        let topicBRow: [String: Any] = [
            "channel": [
                "cid": topicBCid, "id": "ios-bug5-topic-b", "type": "topic", "project_id": "project",
                "parent_cid": parentCid, "e2ee_group_id": parentCid, "mls_enabled": true, "mls_epoch": 1,
                "created_at": joinTime, "updated_at": joinTime
            ],
            "membership": ["user": ["id": user, "project_id": "project"], "channel_role": "member", "created_at": joinTime],
            "members": [["user": ["id": user, "project_id": "project"], "channel_role": "member", "created_at": joinTime]]
        ]

        let f = try fixture(rows: [parentRow], topics: [topicARow, topicBRow], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: parentCid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channelsPayload = try payload([parentRow, topicARow, topicBRow])
        try f.db.writeAndWait { session in
            for ch in channelsPayload.channels {
                let dto = try session.saveChannel(payload: ch, query: nil, cache: nil)
                dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
                dto.mlsFirstDecryptableEpoch = 1
            }
        }

        func makeTopicMessage(_ id: String, targetCid: String, at: String, text: String, msgSeq: UInt64) throws -> [String: Any] {
            var ev = try peer.message(id, at: at, text: text, msgSeq: msgSeq)
            var data = try XCTUnwrap(ev["data"] as? [String: Any])
            data["cid"] = targetCid
            data["e2ee_group_id"] = parentCid
            ev["data"] = data
            return ev
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = try XCTUnwrap(formatter.date(from: "2026-12-04T08:02:00.000Z"))

        // Initial connect & empty sync so conn-1 is synced.
        f.api.events[parentCid] = []
        let conn1 = expectation(description: "conn-1")
        f.center.process(ConnectionStatusUpdated(webSocketConnectionState: .connected(connectionId: "conn-1"))) { conn1.fulfill() }
        wait(for: [conn1], timeout: 5)
        awaitState(f) { f.api.synced.contains(where: { $0.contains(parentCid) }) }

        // Topic B receives msg_seq = 1 live while connected (anchors topic B seq = 1).
        let b1Id = "00000000-0000-4000-8000-000000001201"
        let b1Ev = try makeTopicMessage(b1Id, targetCid: topicBCid, at: formatter.string(from: base), text: "topicB-1", msgSeq: 1)
        try injectSocket(b1Ev, into: f)
        awaitState(f) { self.hasPlaintext(f, id: b1Id, text: "topicB-1") }

        // Disconnect!
        let disc = expectation(description: "disconnected")
        f.center.process(ConnectionStatusUpdated(webSocketConnectionState: .disconnected(source: .serverInitiated(error: nil)))) { disc.fulfill() }
        wait(for: [disc], timeout: 5)

        // While offline, peer sends 15 messages to topic A (advancing shared ratchet by 15!)
        // and then topic B msg_seq = 2 (contiguous with topic B's old seq = 1!).
        var topicAEvents: [[String: Any]] = []
        var topicAIds: [String] = []
        for idx in 1...15 {
            let msgId = String(format: "00000000-0000-4000-8000-%012d", 1300 + idx)
            let at = formatter.string(from: base.addingTimeInterval(Double(idx) * 0.1))
            topicAEvents.append(try makeTopicMessage(msgId, targetCid: topicACid, at: at, text: "topicA-\(idx)", msgSeq: UInt64(idx)))
            topicAIds.append(msgId)
        }
        let b2Id = "00000000-0000-4000-8000-000000001202"
        let b2Ev = try makeTopicMessage(b2Id, targetCid: topicBCid, at: formatter.string(from: base.addingTimeInterval(5.0)), text: "topicB-2", msgSeq: 2)

        f.api.events[parentCid] = topicAEvents
        f.api.holdSyncScope = parentCid

        // Reconnect! `performE2eSync` is throttled (2s window) and/or held; live WS delivers topicB-2 IMMEDIATELY!
        let conn2 = expectation(description: "conn-2")
        f.center.process(ConnectionStatusUpdated(webSocketConnectionState: .connected(connectionId: "conn-2"))) { conn2.fulfill() }
        wait(for: [conn2], timeout: 5)

        try injectSocket(b2Ev, into: f)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertFalse(
            hasPlaintext(f, id: b2Id, text: "topicB-2"),
            "Cross-topic live WS msg_seq=2 after reconnect MUST defer until post-connect scope_sync completes"
        )

        // Wait for throttled reconnect sync to reach the held HTTP call, then release it.
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        f.api.lock.lock()
        let reply = f.api.syncReply
        f.api.syncReply = nil
        f.api.holdSyncScope = nil
        f.api.lock.unlock()
        reply?()

        let inbox = E2eeDurableInboxStore(database: f.db)
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: parentCid)?.eventId) == topicAIds[14]
                && self.hasPlaintext(f, id: b2Id, text: "topicB-2")
        }

        for idx in 0..<15 {
            var text: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                text = MessageDecryptDTO.load(messageId: topicAIds[idx], context: f.db.backgroundReadOnlyContext)?.text
            }
            XCTAssertEqual(text, "topicA-\(idx + 1)", "Topic A message #\(idx + 1) must survive reconnect")
        }
        XCTAssertTrue(hasPlaintext(f, id: b2Id, text: "topicB-2"))
        let repairs = repairIssues(in: f, scopeCid: parentCid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs.map { "\($0.category):\($0.details ?? "")" })")
    }

    /// Reproduces `BUG-IOS-BATCH-DRAIN-STALE-CIPHERTEXT-BLOCKS-SCOPE-01`:
    /// When `POST /channels/.../query` has already persisted `MessageDTO` with a newer edited
    /// ciphertext before `scope_sync` replays the original pre-edit `application` event followed by
    /// the `message_updated` event, `drainApplicationBatchIfPossible` MUST catch
    /// `E2eCachedAttachmentsError.staleCiphertext`, advance the OpenMLS ratchet + durable inbox
    /// cursor past the pre-edit event without blocking the scope, and let `message_updated` save
    /// the final edited plaintext cleanly.
    func testScopeSyncBatchDrainHandlesPreSeededNewerEditedCiphertextWithoutBlockingScope() throws {
        let cid = "team:project:ios-bug8-stale-edit-drain"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }

        let editMsgId = "00000000-0000-4000-8000-000000001401"
        let followUpId = "00000000-0000-4000-8000-000000001402"
        let updateEventId = "00000000-0000-4000-8000-000000001499"

        let origApp = try peer.message(editMsgId, at: "2026-12-04T08:01:01.000Z", text: "edit-original", msgSeq: 1)
        let editedCipher = try peer.group.createMessage(
            provider: peer.provider,
            sender: peer.identity,
            plaintext: try JSONEncoder().encode(E2ePayload(text: "edit-final", attachments: [], stickerUrl: nil))
        )
        try peer.group.saveState(provider: peer.provider)
        let followUpApp = try peer.message(followUpId, at: "2026-12-04T08:01:03.000Z", text: "after-edit-msg", msgSeq: 2)

        let updateEvent: [String: Any] = [
            "event_id": updateEventId,
            "created_at": "2026-12-04T08:01:02.000Z",
            "type": "message_updated",
            "cid": cid,
            "parent_cid": cid,
            "data": [
                "event_seq": 2,
                "created_at": "2026-12-04T08:01:02.000Z",
                "user": ["id": "fixture-peer", "project_id": "project"],
                "message": [
                    "id": editMsgId,
                    "cid": cid,
                    "type": "regular",
                    "content_type": "mls",
                    "text": "",
                    "created_at": "2026-12-04T08:01:01.000Z",
                    "updated_at": "2026-12-04T08:01:02.000Z",
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "mls_ciphertext": editedCipher.base64EncodedString(),
                    "mls_epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "e2ee_group_id": cid,
                    "msg_seq": 1
                ]
            ]
        ]

        // Pre-seed MessageDTO with the NEWER edited ciphertext (simulating REST `POST /query`).
        let editedWsEvent: [String: Any] = [
            "type": "message.new",
            "cid": cid,
            "message": [
                "id": editMsgId,
                "cid": cid,
                "type": "regular",
                "text": "",
                "mls_ciphertext": editedCipher.base64EncodedString(),
                "mls_epoch": peer.group.epoch(),
                "user": ["id": "fixture-peer", "project_id": "project"],
                "created_at": "2026-12-04T08:01:01.000Z",
                "updated_at": "2026-12-04T08:01:02.000Z"
            ],
            "user": ["id": "fixture-peer", "project_id": "project"],
            "created_at": "2026-12-04T08:01:01.000Z"
        ]
        // Persist pre-seeded edited MessageDTO directly (without triggering realtime decrypt).
        try f.db.writeAndWait { session in
            let row = try session.saveMessage(
                payload: try JSONDecoder.ermis.decode(
                    MessagePayload.self,
                    from: JSONSerialization.data(withJSONObject: editedWsEvent["message"]!)
                ),
                for: id,
                syncOwnReactions: false,
                cache: nil
            )
            row.encryptedData = editedCipher
        }

        // Now scope_sync delivers [origApp, updateEvent, followUpApp].
        f.api.events[cid] = [origApp, updateEvent, followUpApp]
        f.repo.performE2eChannelSync(cid: id)

        let inbox = E2eeDurableInboxStore(database: f.db)
        func hasDecryptText(_ messageId: String, expected: String) -> Bool {
            var actual: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                actual = MessageDecryptDTO.load(messageId: messageId, context: f.db.backgroundReadOnlyContext)?.text
            }
            return actual == expected
        }
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == followUpId
                && self.hasPlaintext(f, id: editMsgId, text: "edit-final")
                && hasDecryptText(followUpId, expected: "after-edit-msg")
        }

        XCTAssertTrue(hasPlaintext(f, id: editMsgId, text: "edit-final"))
        XCTAssertTrue(hasDecryptText(followUpId, expected: "after-edit-msg"))
        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs.map { "\($0.category):\($0.details ?? "")" })")
    }

    /// BUG-IOS-INPLACE-EDITED-APP-BURNS-RATCHET-KEY-01 (BUG #9A):
    /// Bellboy `/v1/e2ee/scope_sync` returns the mutated-in-place `messages`-table row for an
    /// `application` event (`updated_at > created_at`, carrying the NEWER edited ciphertext)
    /// BEFORE the subsequent `message_updated` event carrying the IDENTICAL edited ciphertext.
    /// If local `MessageDTO` still holds the OLDER pre-edit ciphertext (from live WS `message.new`),
    /// `drainApplicationBatchIfPossible` MUST promote `MessageDTO.encryptedData` & `updatedAt`
    /// before calling `saveMessageDecrypt` so the edited plaintext is cached under the edited
    /// ciphertext hash — otherwise `saveMessageDecrypt` throws `staleCiphertext`, discards the
    /// plaintext after OpenMLS consumed its one-time ratchet key, and the subsequent
    /// `message_updated` hits `SecretReuseError` + `captionUpdateProofMissing`, permanently
    /// bricking the channel.
    func testScopeSyncBatchDrainPromotesNewerInPlaceEditedApplicationRowAndCachesPlaintextForMessageUpdated() throws {
        let cid = "team:project:ios-bug9a-inplace-edit"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }

        let editMsgId = "00000000-0000-4000-8000-000000001501"
        let followUpId = "00000000-0000-4000-8000-000000001502"
        let updateEventId = "00000000-0000-4000-8000-000000001599"

        let origCipher = try peer.group.createMessage(
            provider: peer.provider,
            sender: peer.identity,
            plaintext: try JSONEncoder().encode(E2ePayload(text: "pre-edit-v1", attachments: [], stickerUrl: nil))
        )
        let editedCipher = try peer.group.createMessage(
            provider: peer.provider,
            sender: peer.identity,
            plaintext: try JSONEncoder().encode(E2ePayload(text: "edited-v2-inplace", attachments: [], stickerUrl: nil))
        )
        try peer.group.saveState(provider: peer.provider)
        let followUpApp = try peer.message(followUpId, at: "2026-12-04T08:02:03.000Z", text: "after-inplace-edit", msgSeq: 2)

        // Pre-seed local MessageDTO with OLDER pre-edit ciphertext (simulating live WS `message.new` at t1).
        let oldMsgJson: [String: Any] = [
            "id": editMsgId,
            "cid": cid,
            "type": "regular",
            "text": "",
            "mls_ciphertext": origCipher.base64EncodedString(),
            "mls_epoch": peer.group.epoch(),
            "user": ["id": "fixture-peer", "project_id": "project"],
            "created_at": "2026-12-04T08:02:01.000Z",
            "updated_at": "2026-12-04T08:02:01.000Z"
        ]
        try f.db.writeAndWait { session in
            let row = try session.saveMessage(
                payload: try JSONDecoder.ermis.decode(
                    MessagePayload.self,
                    from: JSONSerialization.data(withJSONObject: oldMsgJson)
                ),
                for: id,
                syncOwnReactions: false,
                cache: nil
            )
            row.encryptedData = origCipher
        }

        // Bellboy mutated-in-place `application` event (created_at=t1, updated_at=t2 > t1, EDITED ciphertext).
        let inPlaceEditedApp: [String: Any] = [
            "event_id": editMsgId,
            "created_at": "2026-12-04T08:02:01.000Z",
            "type": "application",
            "cid": cid,
            "parent_cid": cid,
            "data": [
                "id": editMsgId,
                "cid": cid,
                "type": "regular",
                "content_type": "mls",
                "text": "",
                "created_at": "2026-12-04T08:02:01.000Z",
                "updated_at": "2026-12-04T08:02:02.000Z",
                "user": ["id": "fixture-peer", "project_id": "project"],
                "mls_ciphertext": editedCipher.base64EncodedString(),
                "mls_epoch": peer.group.epoch(),
                "group_generation": 0,
                "e2ee_group_id": cid,
                "msg_seq": 1
            ]
        ]
        // Subsequent `message_updated` carrying the EXACT SAME edited ciphertext!
        let updateEvent: [String: Any] = [
            "event_id": updateEventId,
            "created_at": "2026-12-04T08:02:02.000Z",
            "type": "message_updated",
            "cid": cid,
            "parent_cid": cid,
            "data": [
                "event_seq": 2,
                "created_at": "2026-12-04T08:02:02.000Z",
                "user": ["id": "fixture-peer", "project_id": "project"],
                "message": [
                    "id": editMsgId,
                    "cid": cid,
                    "type": "regular",
                    "content_type": "mls",
                    "text": "",
                    "created_at": "2026-12-04T08:02:01.000Z",
                    "updated_at": "2026-12-04T08:02:02.000Z",
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "mls_ciphertext": editedCipher.base64EncodedString(),
                    "mls_epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "e2ee_group_id": cid,
                    "msg_seq": 1
                ]
            ]
        ]

        f.api.events[cid] = [inPlaceEditedApp, updateEvent, followUpApp]
        f.repo.performE2eChannelSync(cid: id)

        let inbox = E2eeDurableInboxStore(database: f.db)
        func hasDecryptText(_ messageId: String, expected: String) -> Bool {
            var actual: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                actual = MessageDecryptDTO.load(messageId: messageId, context: f.db.backgroundReadOnlyContext)?.text
            }
            return actual == expected
        }
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == followUpId
                && self.hasPlaintext(f, id: editMsgId, text: "edited-v2-inplace")
                && hasDecryptText(followUpId, expected: "after-inplace-edit")
        }

        XCTAssertTrue(hasPlaintext(f, id: editMsgId, text: "edited-v2-inplace"))
        XCTAssertTrue(hasDecryptText(followUpId, expected: "after-inplace-edit"))
        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertTrue(repairs.isEmpty, "Expected 0 repair issues, got \(repairs.map { "\($0.category):\($0.details ?? "")" })")
    }

    /// BUG-IOS-UNRECOVERABLE-MESSAGE-UPDATED-BLOCKS-SCOPE-01 (BUG #9B):
    /// If a single encrypted `message_updated` suffers a terminal MLS crypto failure
    /// (e.g. corrupted ciphertext or already-consumed ratchet key), `E2eRepository` must
    /// record a repair issue and advance the durable inbox cursor past that one event so
    /// subsequent messages and commits drain cleanly instead of permanently bricking the scope.
    func testScopeSyncUnrecoverableCryptoFailureOnMessageUpdatedAdvancesCursorWithoutBlockingScope() throws {
        let cid = "team:project:ios-bug9b-unrecoverable-edit"
        let id = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let joinTime = "2026-12-04T08:00:00.000Z"
        let f = try fixture(rows: [row(cid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: joinTime)
            _ = try client.joinWithWelcome(cid: cid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let channel = try payload([row(cid)]).channels[0]
        try f.db.writeAndWait { session in
            let dto = try session.saveChannel(payload: channel, query: nil, cache: nil)
            dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-12-04T08:00:00Z")?.bridgeDate
            dto.mlsFirstDecryptableEpoch = 1
        }

        let badMsgId = "00000000-0000-4000-8000-000000001601"
        let badUpdateId = "00000000-0000-4000-8000-000000001699"
        let followUpId = "00000000-0000-4000-8000-000000001602"
        let followUpApp = try peer.message(followUpId, at: "2026-12-04T08:03:03.000Z", text: "after-corrupt-edit", msgSeq: 2)

        let corruptUpdate: [String: Any] = [
            "event_id": badUpdateId,
            "created_at": "2026-12-04T08:03:02.000Z",
            "type": "message_updated",
            "cid": cid,
            "parent_cid": cid,
            "data": [
                "event_seq": 2,
                "created_at": "2026-12-04T08:03:02.000Z",
                "user": ["id": "fixture-peer", "project_id": "project"],
                "message": [
                    "id": badMsgId,
                    "cid": cid,
                    "type": "regular",
                    "content_type": "mls",
                    "text": "",
                    "created_at": "2026-12-04T08:03:01.000Z",
                    "updated_at": "2026-12-04T08:03:02.000Z",
                    "user": ["id": "fixture-peer", "project_id": "project"],
                    "mls_ciphertext": Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04]).base64EncodedString(),
                    "mls_epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "e2ee_group_id": cid,
                    "msg_seq": 1
                ]
            ]
        ]

        f.api.events[cid] = [corruptUpdate, followUpApp]
        f.repo.performE2eChannelSync(cid: id)

        let inbox = E2eeDurableInboxStore(database: f.db)
        func hasDecryptText(_ messageId: String, expected: String) -> Bool {
            var actual: String?
            f.db.backgroundReadOnlyContext.performAndWait {
                actual = MessageDecryptDTO.load(messageId: messageId, context: f.db.backgroundReadOnlyContext)?.text
            }
            return actual == expected
        }
        awaitState(f) {
            (try? inbox.applyCursor(accountId: self.user, scopeCid: cid)?.eventId) == followUpId
                && hasDecryptText(followUpId, expected: "after-corrupt-edit")
        }

        XCTAssertTrue(hasDecryptText(followUpId, expected: "after-corrupt-edit"))
        let repairs = repairIssues(in: f, scopeCid: cid)
        XCTAssertEqual(repairs.count, 1, "Expected exactly 1 repair issue recorded for the corrupt edit")
    }

    func testActivePriorityChannelOverridesStreakCapAndLifoPreemptsPreparing() throws {
        let ids = (0..<8).map { String(format: "team:project:prio-prep-%02d", $0) }
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        f.api.holdScope = ids[0]
        f.updater.update(channelListQuery: query(), userId: user)
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }

        // User rapidly clicks channel 4 -> 5 -> 7; channel 7 (latest active) must jump ahead of
        // background channels 1..3 and even override the priorityStreak < 2 cap to settle .ready first.
        let ready4 = expectation(description: "ch4 ready")
        let ready5 = expectation(description: "ch5 ready")
        let ready7 = expectation(description: "ch7 ready first among clicked")
        var settledOrder: [String] = []
        let orderLock = NSLock()
        func record(_ cid: String) { orderLock.lock(); settledOrder.append(cid); orderLock.unlock() }

        f.repo.ensureE2eeReady(for: try ChannelId(cid: ids[4])) { state in XCTAssertEqual(state, .ready); record(ids[4]); ready4.fulfill() }
        f.repo.ensureE2eeReady(for: try ChannelId(cid: ids[5])) { state in XCTAssertEqual(state, .ready); record(ids[5]); ready5.fulfill() }
        f.repo.ensureE2eeReady(for: try ChannelId(cid: ids[7])) { state in XCTAssertEqual(state, .ready); record(ids[7]); ready7.fulfill() }

        releaseHead(f)
        wait(for: [ready7, ready4, ready5], timeout: 10)
        awaitState(f) { f.repo.sessionProgress.snapshot?.readyChannels == 8 }

        XCTAssertEqual(settledOrder.first, ids[7], "Latest active channel must settle first (LIFO active preemption)")
        XCTAssertTrue(f.api.synced.contains(Set([ids[7]])), "Clicked active channel must get dedicated point sync before background batch")
    }

    func testClickedChannelPreemptsInFlightMultiPageSyncAndResumesBackground() throws {
        let ids = (0..<4).map { String(format: "team:project:prio-sync-%02d", $0) }
        let target = ids[3]
        let f = try fixture(rows: ids.map { row($0) }, groups: ids)
        let saved = try payload(ids.map { row($0) })
        try f.db.writeAndWait { session in
            for item in saved.channels { _ = try session.saveChannel(payload: item, query: nil, cache: nil) }
        }
        // Observe recovery control matching f.api's default non-blocked response (`incident_id: null`).
        let control = try JSONDecoder().decode(MlsRecoveryControl.self, from: JSONSerialization.data(withJSONObject: [
            "incident_id": NSNull(), "recovery_action": "none",
            "recovery_revision": "1", "repair_retry_until": NSNull()
        ]))
        let identity = try XCTUnwrap(f.client.identity)
        let signer = SHA256.hash(data: identity.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        let deviceId = try XCTUnwrap(f.client.currentDeviceId)
        for cid in ids {
            let cp = MlsRecoveryControlCheckpoint(userId: user, deviceId: deviceId, signerSha256: signer,
                                                  cid: cid, generation: 0, groupId: nil, control: control)
            _ = try f.client.recoveryControlStore().observe(cp, assertCurrent: {})
        }

        var targetPage = 0
        var bgPage = 0
        f.api.holdSyncScope = ids[0]
        f.api.holdSyncAfter = 0
        f.api.syncPayload = { body in
            var channels: [String: Any] = [:]
            for (cid, _) in body.cursors {
                if cid == target {
                    targetPage += 1
                    if targetPage == 1 {
                        channels[cid] = ["events": [] as [[String: Any]], "has_more": true, "filtered_cursor_safe": true,
                                         "next_cursor": ["created_at": "2026-11-19T00:01:00Z", "event_id": "00000000-0000-4000-8000-000000000001"]]
                    } else {
                        channels[cid] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                    }
                } else {
                    bgPage += 1
                    channels[cid] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                }
            }
            return ["channels": channels]
        }

        // Start full multi-scope reconnect sync; hold the initial 4-channel HTTP page.
        f.repo.performE2eSync(trigger: "fixture_reconnect")
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }

        // User clicks `target` while the 4-channel page is in flight.
        let targetReady = expectation(description: "Clicked channel finishes multi-page catchup via dedicated single-scope turn")
        f.repo.prepareForegroundConversation(try ChannelId(cid: target)) { state in
            XCTAssertEqual(state, .ready)
            targetReady.fulfill()
        }
        awaitState(f) { f.repo.readiness(for: try! ChannelId(cid: target)) != .ready }

        // Release page 1; target has `has_more = true`, so it must preempt remaining background channels
        // and fetch a dedicated single-scope page 2 before deferred background channels resume!
        f.api.lock.lock()
        let firstReply = f.api.syncReply
        f.api.syncReply = nil
        f.api.holdSyncScope = nil
        f.api.lock.unlock()
        firstReply?()

        wait(for: [targetReady], timeout: 8)
        awaitState(f) { !f.repo.sessionProgress.hasPendingWork }

        XCTAssertTrue(
            f.api.synced.count >= 3 && f.api.synced[1] == Set([target]),
            "Expected dedicated single-scope sync page for clicked channel \(target) immediately after page 1, got \(f.api.synced)"
        )
        XCTAssertEqual(f.api.synced.reduce(into: Set<String>()) { $0.formUnion($1) }, Set(ids),
                       "All background channels must still be covered after priority preemption")
    }

    func testPerScopeRealtimeUnblocksImmediatelyForPrioritizedChannelWhileBackgroundSyncContinues() throws {
        let bgCid = "team:project:prio-rt-bg"
        let fgCid = "team:project:prio-rt-fg"
        let peer = try Peer(fgCid)
        let f = try fixture(rows: [row(bgCid), row(fgCid)], groups: [bgCid], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: "2026-11-19T00:00:01Z")
            _ = try client.joinWithWelcome(cid: fgCid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let saved = try payload([row(bgCid), row(fgCid)])
        try f.db.writeAndWait { session in
            for item in saved.channels {
                let dto = try session.saveChannel(payload: item, query: nil, cache: nil)
                if dto.cid == fgCid {
                    dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-11-19T00:00:01Z")?.bridgeDate
                    dto.mlsFirstDecryptableEpoch = 1
                }
            }
        }
        let control = try JSONDecoder().decode(MlsRecoveryControl.self, from: JSONSerialization.data(withJSONObject: [
            "incident_id": NSNull(), "recovery_action": "none",
            "recovery_revision": "1", "repair_retry_until": NSNull()
        ]))
        let identity = try XCTUnwrap(f.client.identity)
        let signer = SHA256.hash(data: identity.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        let deviceId = try XCTUnwrap(f.client.currentDeviceId)
        for cid in [bgCid, fgCid] {
            let cp = MlsRecoveryControlCheckpoint(userId: user, deviceId: deviceId, signerSha256: signer,
                                                  cid: cid, generation: 0, groupId: nil, control: control)
            _ = try f.client.recoveryControlStore().observe(cp, assertCurrent: {})
        }

        // Page 1 completes fgCid (`has_more=false`) while bgCid has `has_more=true`; hold bgCid page 2
        // so global `isSyncing` stays true while fgCid is already caught up!
        var bgCalls = 0
        f.api.holdSyncScope = bgCid
        f.api.holdSyncAfter = 1
        f.api.syncPayload = { body in
            var channels: [String: Any] = [:]
            for (cid, _) in body.cursors {
                if cid == bgCid {
                    bgCalls += 1
                    if bgCalls == 1 {
                        channels[cid] = ["events": [] as [[String: Any]], "has_more": true, "filtered_cursor_safe": true,
                                         "next_cursor": ["created_at": "2026-11-19T00:01:00Z", "event_id": "00000000-0000-4000-8000-000000000001"]]
                    } else {
                        channels[cid] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                    }
                } else {
                    channels[cid] = ["events": [] as [[String: Any]], "has_more": false, "next_cursor": NSNull()]
                }
            }
            return ["channels": channels]
        }

        let connDone = expectation(description: "connected processed")
        f.center.process(ConnectionStatusUpdated(webSocketConnectionState: .connected(connectionId: "conn-prio-rt"))) {
            connDone.fulfill()
        }
        wait(for: [connDone], timeout: 5)

        // Wait until page 2 of bgCid is held in flight (page 1 already finished fgCid!).
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.syncReply != nil }
        awaitState(f) { f.repo.readiness(for: try! ChannelId(cid: fgCid)) == .ready }

        // Inject a live WebSocket message on fgCid while bgCid's sync HTTP is STILL HELD.
        let rtId = "00000000-0000-4000-8000-000000000099"
        let rtText = "live realtime while bg still syncing"
        let rtEvent = try peer.message(rtId, at: "2026-11-19T00:02:00Z", text: rtText, msgSeq: 1)
        try injectSocket(rtEvent, into: f)

        // fgCid MUST decrypt realtime immediately without waiting for bgCid's held HTTP!
        awaitState(f) { self.hasPlaintext(f, id: rtId, text: rtText) }
        XCTAssertTrue(hasPlaintext(f, id: rtId, text: rtText))
        f.api.lock.lock()
        let bgStillHeld = f.api.syncReply != nil
        let bgReply = f.api.syncReply
        f.api.syncReply = nil
        f.api.holdSyncScope = nil
        f.api.lock.unlock()
        XCTAssertTrue(bgStillHeld, "Background channel sync must still have been in flight when fgCid realtime decrypted")
        bgReply?()
        awaitState(f) { !f.repo.sessionProgress.hasPendingWork }
    }

    func testOpeningAlreadyJoinedChannelDuringPreparingTriggersImmediateSingleScopeOfflineSync() throws {
        let bgCid = "team:project:t2-bg-unjoined"
        let fgCid = "team:project:t2-fg-joined"
        let fgId = try ChannelId(cid: fgCid)
        let peer = try Peer(fgCid)
        let f = try fixture(rows: [row(bgCid), row(fgCid)], groups: [], prepare: { client in
            let (_, welcome, tree) = try peer.welcome(client, user: self.user, at: "2026-11-19T00:00:01Z")
            _ = try client.joinWithWelcome(cid: fgCid, welcome: welcome, ratchetTree: tree, expectedEpoch: 1)
        })
        try persistInvitationAccount(in: f)
        let saved = try payload([row(bgCid), row(fgCid)])
        try f.db.writeAndWait { session in
            for item in saved.channels {
                let dto = try session.saveChannel(payload: item, query: nil, cache: nil)
                if dto.cid == fgCid {
                    dto.mlsGroupJoinedAt = ISO8601DateFormatter().date(from: "2026-11-19T00:00:01Z")?.bridgeDate
                    dto.mlsFirstDecryptableEpoch = 1
                }
            }
        }
        let control = try JSONDecoder().decode(MlsRecoveryControl.self, from: JSONSerialization.data(withJSONObject: [
            "incident_id": NSNull(), "recovery_action": "none",
            "recovery_revision": "1", "repair_retry_until": NSNull()
        ]))
        let identity = try XCTUnwrap(f.client.identity)
        let signer = SHA256.hash(data: identity.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        let deviceId = try XCTUnwrap(f.client.currentDeviceId)
        let cp = MlsRecoveryControlCheckpoint(userId: user, deviceId: deviceId, signerSha256: signer,
                                              cid: fgCid, generation: 0, groupId: nil, control: control)
        _ = try f.client.recoveryControlStore().observe(cp, assertCurrent: {})

        let offlineMsgId = "00000000-0000-4000-8000-000000000201"
        let offlineText = "offline batch message decrypted while bg preparing"
        let offlineEvent = try peer.message(offlineMsgId, at: "2026-11-19T00:01:00Z", text: offlineText, msgSeq: 1)
        f.api.setEvents([offlineEvent], scope: fgCid)

        // Hold background unjoined channel inside `Preparing...` (`GET mlsGeneration` held!).
        f.api.holdScope = bgCid
        f.repo.handleNewEncryptedChannels([try ChannelId(cid: bgCid)])
        awaitState(f) { f.api.lock.lock(); defer { f.api.lock.unlock() }; return f.api.scopeReply != nil }

        // User opens already-joined `fgCid` while `bgCid` is STILL stuck in `Preparing...`.
        let readyExp = expectation(description: "fg ready")
        f.repo.prepareForegroundConversation(fgId) { state in
            XCTAssertEqual(state, .ready)
            readyExp.fulfill()
        }
        wait(for: [readyExp], timeout: 5)

        // Single-scope `/e2e/sync` for `fgCid` MUST fire immediately and decrypt `offlineMsgId`
        // while `bgCid` is STILL held in `Preparing...`!
        let hasCachedPlaintext = { () -> Bool in
            var found = false
            f.db.backgroundReadOnlyContext.performAndWait {
                found = MessageDecryptDTO.load(messageId: offlineMsgId, context: f.db.backgroundReadOnlyContext)?.text == offlineText
            }
            return found
        }
        awaitState(f) { hasCachedPlaintext() }
        XCTAssertTrue(hasCachedPlaintext())
        XCTAssertTrue(f.api.synced.contains(Set([fgCid])), "Expected single-scope sync for \(fgCid), got \(f.api.synced)")

        f.api.lock.lock()
        let bgStillHeld = f.api.scopeReply != nil
        let bgReply = f.api.scopeReply
        f.api.scopeReply = nil
        f.api.holdScope = nil
        f.api.lock.unlock()
        XCTAssertTrue(bgStillHeld, "Background channel must still be held in Preparing when fgCid decrypted offline messages")
        bgReply?()
    }

    func testSessionSyncProgressReportsChannelSyncErrorForBlockedOrFailedScopesAndTopics() {
        let progress = SessionSyncProgress()
        let owner = progress.owner
        let ticket = progress.beginInventory()!
        let parentScope = "team:project:scope-err"
        let topicCid = "topic:project:topic-err"
        let healthyCid = "messaging:project:healthy"
        progress.finishInventory(
            ticket,
            channels: [
                parentScope: parentScope,
                topicCid: parentScope,
                healthyCid: healthyCid
            ],
            retry: {}
        )

        XCTAssertFalse(progress.hasChannelSyncError(for: parentScope))
        XCTAssertFalse(progress.hasChannelSyncError(for: topicCid))
        XCTAssertFalse(progress.hasChannelSyncError(for: healthyCid))

        progress.record(scope: parentScope, result: .blocked, owner: owner)
        XCTAssertTrue(progress.hasChannelSyncError(for: parentScope))
        XCTAssertTrue(progress.hasChannelSyncError(for: topicCid))
        XCTAssertFalse(progress.hasChannelSyncError(for: healthyCid))

        progress.record(scope: parentScope, result: .pending, owner: owner)
        XCTAssertFalse(progress.hasChannelSyncError(for: parentScope))
        XCTAssertFalse(progress.hasChannelSyncError(for: topicCid))

        progress.record(scope: parentScope, result: .failed, owner: owner)
        XCTAssertTrue(progress.hasChannelSyncError(for: parentScope))
        XCTAssertTrue(progress.hasChannelSyncError(for: topicCid))

        progress.record(scope: parentScope, result: .ready, owner: owner)
        XCTAssertFalse(progress.hasChannelSyncError(for: parentScope))
        XCTAssertFalse(progress.hasChannelSyncError(for: topicCid))
    }

    private func repairIssues(in f: Fixture, scopeCid: String) -> [(category: String, details: String?)] {
        var rows: [(category: String, details: String?)] = []
        f.db.backgroundReadOnlyContext.performAndWait {
            let request = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND resolvedAt == nil",
                self.user,
                scopeCid
            )
            rows = ((try? f.db.backgroundReadOnlyContext.fetch(request)) ?? []).map {
                ($0.category, $0.details)
            }
        }
        return rows
    }
}
