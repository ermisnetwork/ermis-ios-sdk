//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import open_mls_ios
import XCTest
@testable import ErmisChat

final class B06ExternalJoinInlineCursorTests: XCTestCase {
    private let user = "b06-user"

    // MARK: - Test Doubles & Fixture Helpers

    private final class MemorySecureStore: MlsDeviceIdSecureStoring {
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

        init(_ cid: String) throws {
            self.cid = cid
            self.identity = try Identity(provider: provider, userId: "b06-peer")
            self.group = try Group.createWithCid(provider: provider, founder: identity, cid: cid)
            try group.saveState(provider: provider)
        }

        func groupInfoBytes() throws -> Data {
            try group.exportGroupInfo(provider: provider, sender: identity, withRatchetTree: true)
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
                "user": ["id": "b06-peer", "project_id": "proj"],
                "mls_ciphertext": cipher.base64EncodedString(),
                "mls_epoch": group.epoch(),
                "group_generation": 0,
                "e2ee_group_id": cid,
            ]
            return ["event_id": id, "created_at": at, "type": "application", "data": data]
        }
    }

    private enum PostBehavior {
        case inlineValid(acceptedAt: String, acceptedAtSec: UInt64, eventId: String, overlapMs: Int64?)
        case inlineCustom(receiptJSON: [String: Any], cursorJSON: [String: Any]?)
        case legacyNoInlineFields
        case failure(Error)
        case raw202Body(Data)
    }

    private final class B06MockAPIClient: APIClient {
        let lock = NSLock()
        var roots: [[String: Any]] = []
        var groupInfoPayload: [String: Any]?
        var postBehavior: PostBehavior = .legacyNoInlineFields
        var postBehaviorQueue: [PostBehavior] = []
        var receiptOverride: ((String, [String: Any]?) -> Result<[String: Any], Error>)?
        var onSubmission: (([String: Any]) throws -> Void)?
        var eventsByScope: [String: [[String: Any]]] = [:]
        var receiptAcceptedAtSec: UInt64?
        var defaultCommitEventId = "01945f2c-0000-7000-8000-000000000002"

        private(set) var externalJoinPostCount = 0
        private(set) var receiptGetCount = 0
        private(set) var submittedBodies: [[String: Any]] = []
        private(set) var scopeSyncCursors: [[String: ScopeSyncCursorPayload]] = []

        func setEvents(_ rows: [[String: Any]], scope: String) {
            let canonical = rows.map { row -> [String: Any] in
                guard row["type"] as? String == "protocol", var data = row["data"] as? [String: Any] else {
                    return row
                }
                var copy = row
                copy["cid"] = scope
                data["event_id"] = row["event_id"]
                data["created_at"] = row["created_at"]
                copy["data"] = data
                return copy
            }
            lock.lock()
            eventsByScope[scope] = canonical
            lock.unlock()
        }

        private static func sha256Hex(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            func replyJSON(_ object: [String: Any]) {
                do {
                    let data = try JSONSerialization.data(withJSONObject: object)
                    completion(.success(try JSONDecoder.default.decode(Response.self, from: data)))
                } catch {
                    completion(.failure(error))
                }
            }

            switch endpoint.path {
            case .channels:
                lock.lock()
                let rows = roots
                lock.unlock()
                guard let query = endpoint.body as? ChannelListQuery,
                      let encoded = try? JSONEncoder.ermis.encode(query),
                      let body = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
                      let filter = body["filter_conditions"] as? [String: Any] else {
                    completion(.failure(ClientError("Invalid channel query")))
                    return
                }
                let isTopics = filter["type"] as? [String] == ["topic"]
                replyJSON(["channels": isTopics ? [] : rows])

            case .mlsGeneration:
                replyJSON([
                    "group_generation": 0,
                    "current_epoch": 0,
                    "membership_version": "b06-fixture",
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
                        "max_group_info_bytes": 1_048_576,
                        "max_ratchet_tree_bytes": 1_048_576,
                        "max_welcome_recipients": 200,
                        "max_welcome_bytes": 6_291_456,
                    ],
                ])

            case .getGroupInfo:
                lock.lock()
                let gi = groupInfoPayload
                lock.unlock()
                if let gi {
                    replyJSON(gi)
                } else {
                    completion(.failure(ClientError("Missing fixture group_info")))
                }

            case .externalJoin(let cid):
                do {
                    let bytes = try XCTUnwrap(endpoint.body as? Data)
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                    try onSubmission?(body)

                    lock.lock()
                    externalJoinPostCount += 1
                    submittedBodies.append(body)
                    let behavior = postBehaviorQueue.isEmpty ? postBehavior : postBehaviorQueue.removeFirst()
                    lock.unlock()

                    let opId = try XCTUnwrap(body["operation_id"] as? String)
                    let commitData = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
                    let giData = try XCTUnwrap((body["group_info"] as? String).flatMap { Data(base64Encoded: $0) })
                    let epoch = (body["epoch"] as? NSNumber)?.uint64Value ?? 0
                    let generation = (body["group_generation"] as? NSNumber)?.uint64Value ?? 0
                    let commitSha = Self.sha256Hex(commitData)
                    let giSha = Self.sha256Hex(giData)

                    var channelResponse: [String: Any] = [
                        "channel": [
                            "cid": cid.rawValue,
                            "type": cid.type.rawValue,
                            "created_at": "2026-11-19T00:00:00Z",
                            "updated_at": "2026-11-19T00:00:00Z",
                            "mls_enabled": true,
                            "member_count": 2,
                        ],
                        "messages": [],
                        "watchers": [],
                        "read": [],
                    ]

                    switch behavior {
                    case .inlineValid(let acceptedAt, let acceptedAtSec, let eventId, let overlapMs):
                        var receiptObj: [String: Any] = [
                            "version": 1,
                            "operation_id": opId,
                            "state": "accepted",
                            "cid": cid.rawValue,
                            "delivery_pending": false,
                            "group_generation": generation,
                            "epoch": epoch,
                            "group_id": generation > 0 ? (body["group_id"] ?? NSNull()) : NSNull(),
                            "event_id": eventId,
                            "commit_sha256": commitSha,
                            "group_info_sha256": giSha,
                            "accepted_at": acceptedAt,
                            "acceptance_context": [
                                "version": 1,
                                "event_id": eventId,
                                "cid": cid.rawValue,
                                "group_generation": generation,
                                "epoch": epoch,
                                "accepted_at": acceptedAtSec,
                                "payload_sha256": commitSha,
                                "provenance": "bellboy_transition_v1",
                            ],
                        ]
                        if generation == 0 {
                            receiptObj["group_id"] = NSNull()
                        }
                        var cursorObj: [String: Any] = [
                            "created_at": acceptedAt,
                            "event_id": eventId,
                            "ordering": "created_at_us_asc_event_id_asc",
                            "visibility_model": "outbox_eventual",
                        ]
                        if let overlapMs {
                            cursorObj["recommended_overlap_ms"] = overlapMs
                        }
                        channelResponse["external_join_receipt"] = receiptObj
                        channelResponse["acceptance_cursor"] = cursorObj
                        replyJSON(channelResponse)

                    case .inlineCustom(let receiptJSON, let cursorJSON):
                        channelResponse["external_join_receipt"] = receiptJSON
                        if let cursorJSON {
                            channelResponse["acceptance_cursor"] = cursorJSON
                        }
                        replyJSON(channelResponse)

                    case .legacyNoInlineFields:
                        replyJSON(channelResponse)

                    case .failure(let error):
                        completion(.failure(error))

                    case .raw202Body(let rawData):
                        do {
                            completion(.success(try JSONDecoder.default.decode(Response.self, from: rawData)))
                        } catch {
                            completion(.failure(error))
                        }
                    }
                } catch {
                    completion(.failure(error))
                }

            case .mlsControl(let path) where path.contains("/external_join/operations/"):
                let operation = String(path.split(separator: "/").last ?? "")
                lock.lock()
                receiptGetCount += 1
                let saved = submittedBodies.last { ($0["operation_id"] as? String) == operation }
                let overrideHandler = receiptOverride
                let receiptCid = (groupInfoPayload?["channel"] as? [String: Any])?["cid"] as? String ?? ""
                let eventId = defaultCommitEventId
                let acceptedAtSec = receiptAcceptedAtSec
                lock.unlock()

                if let overrideHandler {
                    switch overrideHandler(operation, saved) {
                    case .success(let obj): replyJSON(obj)
                    case .failure(let err): completion(.failure(err))
                    }
                    return
                }

                guard let saved,
                      let commitData = (saved["commit"] as? String).flatMap({ Data(base64Encoded: $0) }),
                      let giData = (saved["group_info"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
                    replyJSON([
                        "version": 1,
                        "operation_id": operation,
                        "cid": receiptCid,
                        "state": "outcome_unknown",
                    ])
                    return
                }

                let generation = (saved["group_generation"] as? NSNumber)?.uint64Value ?? 0
                let epoch = (saved["epoch"] as? NSNumber)?.uint64Value ?? 0
                let commitSha = Self.sha256Hex(commitData)
                let giSha = Self.sha256Hex(giData)
                var obj: [String: Any] = [
                    "version": 1,
                    "operation_id": operation,
                    "cid": receiptCid,
                    "state": "accepted",
                    "delivery_pending": false,
                    "group_generation": generation,
                    "epoch": epoch,
                    "group_id": generation > 0 ? (saved["group_id"] ?? NSNull()) : NSNull(),
                    "commit_sha256": commitSha,
                    "group_info_sha256": giSha,
                    "event_id": eventId,
                ]
                if let acceptedAtSec {
                    obj["acceptance_context"] = [
                        "version": 1,
                        "event_id": eventId,
                        "cid": receiptCid,
                        "group_generation": generation,
                        "epoch": epoch,
                        "accepted_at": acceptedAtSec,
                        "payload_sha256": commitSha,
                        "provenance": "bellboy_transition_v1",
                    ]
                }
                replyJSON(obj)

            case .e2eSync:
                guard let body = endpoint.body as? E2eSyncRequestBody else {
                    completion(.failure(ClientError("Invalid sync body")))
                    return
                }
                lock.lock()
                scopeSyncCursors.append(body.cursors)
                let allEvents = eventsByScope
                lock.unlock()

                var channels: [String: Any] = [:]
                for (scope, cursor) in body.cursors {
                    let stored = allEvents[scope] ?? []
                    let page = stored.filter { row in
                        let eventTime = row["created_at"] as? String ?? ""
                        let eventId = row["event_id"] as? String ?? ""
                        return ScopeSyncCursorPayload(createdAt: eventTime, eventId: eventId).isStrictlyAfter(cursor)
                    }
                    let next: Any = page.last.map { ["created_at": $0["created_at"]!, "event_id": $0["event_id"]!] as Any } ?? NSNull()
                    channels[scope] = ["events": page, "has_more": false, "next_cursor": next]
                }
                replyJSON(["channels": channels])

            default:
                completion(.failure(ClientError("Unhandled endpoint: \(endpoint.path.value)")))
            }
        }
    }

    private struct Fixture {
        let db: DatabaseContainer
        let client: MlsClient
        let root: URL
        let defaults: UserDefaults
        let api: B06MockAPIClient
        let repo: E2eRepository
        let updater: ChannelListUpdater
        let center: EventNotificationCenter
        let telemetry: SyncStartupTelemetry
    }

    private func channelRow(cid: String, memberCreatedAt: String = "2026-11-19T00:00:00Z") -> [String: Any] {
        [
            "channel": [
                "cid": cid,
                "type": "team",
                "created_at": "2026-11-19T00:00:00Z",
                "updated_at": "2026-11-19T00:00:00Z",
                "mls_enabled": true,
                "member_count": 2,
            ],
            "messages": [],
            "read": [],
            "topics": [],
            "membership": [
                "user_id": user,
                "user": ["id": user, "project_id": "proj"],
                "channel_role": "member",
                "blocked": false,
                "banned": false,
                "created_at": memberCreatedAt,
            ],
        ]
    }

    private func makeFixture(cid: String, peer: Peer, memberCreatedAt: String = "2026-11-19T00:00:00Z") throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("b06-test-" + UUID().uuidString)
        let suiteName = "b06-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let devices = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: MemorySecureStore())
        let client = MlsClient(storageFolderURL: root, deviceIdStore: devices, userDefaults: defaults, importLegacyStorage: false)
        try client.setup(with: user)

        let db = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !db.persistentStoreCoordinator.persistentStores.isEmpty },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let base = try XCTUnwrap(URL(string: "https://b06-fixture.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = B06MockAPIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )

        let row = channelRow(cid: cid, memberCreatedAt: memberCreatedAt)
        api.roots = [row]
        let giBytes = try peer.groupInfoBytes()
        let giHash = SHA256.hash(data: giBytes).map { String(format: "%02x", $0) }.joined()
        api.groupInfoPayload = [
            "channel": row["channel"] ?? [:],
            "group_info": giBytes.base64EncodedString(),
            "epoch": peer.group.epoch(),
            "hash": giHash,
            "is_stale": false,
            "group_generation": 0,
            "external_join_prerequisite": ["reason": "active_member_recovery"],
        ]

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
            EventDTOConverterMiddleware(),
        ])

        let telemetry = SyncStartupTelemetry()
        telemetry.beginStartupSession(mode: .cold)
        let repo = E2eRepository(database: db, eventNotificationCenter: center, mlsClient: client, apiClient: api)
        repo.syncStartupTelemetry = telemetry
        let updater = ChannelListUpdater(database: db, apiClient: api, e2eRepository: repo)
        return Fixture(
            db: db,
            client: client,
            root: root,
            defaults: defaults,
            api: api,
            repo: repo,
            updater: updater,
            center: center,
            telemetry: telemetry
        )
    }

    private func makeBootstrapQuery() -> ChannelListQuery {
        var q = ChannelListQuery(filter: .allChannels(memberId: user, projectId: "proj"), pageSize: 10)
        q.shouldLoadAllChannels = true
        q.sessionReadinessProjectId = "proj"
        return q
    }

    private func awaitState(_ f: Fixture, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool) {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [exp], timeout: timeout), .completed, file: file, line: line)
    }

    private func hasPlaintext(_ f: Fixture, id: String, text: String) -> Bool {
        var found = false
        try? f.db.writeAndWait { session in
            if let ctx = session as? NSManagedObjectContext {
                found = MessageDecryptDTO.load(messageId: id, context: ctx)?.text == text
            }
        }
        return found
    }

    private func seedChannelInDB(_ f: Fixture, cid: ChannelId) throws {
        let account = try JSONDecoder.ermis.decode(
            CurrentUserPayload.self,
            from: Data(#"{"id":"\#(user)","name":"B06 User"}"#.utf8)
        )
        try f.db.writeAndWait { session in
            try session.saveCurrentUser(payload: account, projectId: "proj")
            guard let ctx = session as? NSManagedObjectContext else { return }
            let channel = ChannelDTO.loadOrCreate(cid: cid, context: ctx, cache: nil)
            channel.mlsEnabled = true
            let userDTO = UserDTO.loadOrCreate(id: self.user, projectId: "proj", context: ctx, cache: nil)
            userDTO.projectId = "proj"
            let member = MemberDTO.loadOrCreate(userId: self.user, channelId: cid, context: ctx, cache: nil)
            member.user = userDTO
            member.channelRoleRaw = MemberRole.member.rawValue
            member.memberCreatedAt = Date(timeIntervalSince1970: 1_700_000_000).bridgeDate
            channel.membership = member
            channel.members.insert(member)
        }
    }

    private func injectSocketMessage(_ event: [String: Any], cid: String, into f: Fixture) throws {
        let message = try XCTUnwrap(event["data"] as? [String: Any])
        let bytes = try JSONSerialization.data(withJSONObject: [
            "type": "message.new",
            "cid": cid,
            "channel": channelRow(cid: cid)["channel"] ?? [:],
            "user": message["user"] ?? [:],
            "created_at": event["created_at"] ?? "",
            "message": message,
        ])
        let decoded = try EventDecoder().decode(from: bytes)
        let exp = expectation(description: "inject socket message")
        f.center.process([decoded]) { exp.fulfill() }
        wait(for: [exp], timeout: 5)
    }

    // MARK: - 1. Capability & Payload Wire Contract Decoding

    func testServerCapabilitiesDecodesInlineExternalJoinReceiptFlagAndLegacyFallback() throws {
        let b06JSON = #"""
        {
          "api_version": 1,
          "features": {
            "inline_external_join_receipt": true,
            "batch_external_join": false,
            "kp_health_v2": true,
            "self_remove_implicit": true,
            "e2ee_invite_join_mode": true
          }
        }
        """#
        let decoded = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(b06JSON.utf8))
        XCTAssertTrue(decoded.features.inlineExternalJoinReceipt)

        let disabledJSON = #"{"api_version":1,"features":{"inline_external_join_receipt":false}}"#
        let disabled = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(disabledJSON.utf8))
        XCTAssertFalse(disabled.features.inlineExternalJoinReceipt)

        let legacyJSON = #"{"api_version":1,"features":{"self_remove_implicit":true}}"#
        let legacy = try JSONDecoder().decode(ServerCapabilitiesPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(legacy.features.inlineExternalJoinReceipt)

        XCTAssertFalse(ServerCapabilitiesPayload.fallback.features.inlineExternalJoinReceipt)
    }

    func testChannelPayloadDecodesInlineReceiptAndAcceptanceCursorAndToleratesLegacyAndMalformed() throws {
        let groupIdBytes = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let groupIdB64 = groupIdBytes.base64EncodedString()
        let commitHex = String(repeating: "a", count: 64)
        let giHex = String(repeating: "b", count: 64)
        let fullJSON = #"""
        {
          "channel": {
            "cid": "team:proj:b06-wire",
            "type": "team",
            "created_at": "2026-12-21T02:00:00Z",
            "updated_at": "2026-12-21T02:00:00Z",
            "mls_enabled": true,
            "member_count": 2
          },
          "messages": [],
          "watchers": [],
          "read": [],
          "external_join_receipt": {
            "version": 1,
            "operation_id": "01945f2c-0000-7000-8000-000000000001",
            "state": "accepted",
            "cid": "team:proj:b06-wire",
            "delivery_pending": false,
            "group_generation": 1,
            "epoch": 11,
            "group_id": "\#(groupIdB64)",
            "event_id": "01945f2c-0000-7000-8000-000000000002",
            "commit_sha256": "\#(commitHex)",
            "group_info_sha256": "\#(giHex)",
            "accepted_at": "2026-12-21T03:00:00.123456Z",
            "acceptance_context": {
              "version": 1,
              "event_id": "01945f2c-0000-7000-8000-000000000002",
              "cid": "team:proj:b06-wire",
              "group_generation": 1,
              "epoch": 11,
              "accepted_at": 1797822000,
              "payload_sha256": "\#(commitHex)",
              "provenance": "bellboy_transition_v1"
            }
          },
          "acceptance_cursor": {
            "created_at": "2026-12-21T03:00:00.123456Z",
            "event_id": "01945f2c-0000-7000-8000-000000000002",
            "ordering": "created_at_us_asc_event_id_asc",
            "visibility_model": "outbox_eventual",
            "recommended_overlap_ms": 2000
          }
        }
        """#
        let payload = try JSONDecoder.default.decode(ChannelPayload.self, from: Data(fullJSON.utf8))
        let receipt = try XCTUnwrap(payload.externalJoinReceipt)
        XCTAssertEqual(receipt.version, 1)
        XCTAssertEqual(receipt.operationId, "01945f2c-0000-7000-8000-000000000001")
        XCTAssertEqual(receipt.state, "accepted")
        XCTAssertEqual(receipt.cid, "team:proj:b06-wire")
        XCTAssertEqual(receipt.deliveryPending, false)
        XCTAssertEqual(receipt.groupGeneration, 1)
        XCTAssertEqual(receipt.epoch, 11)
        XCTAssertEqual(receipt.groupId, groupIdB64)
        XCTAssertEqual(receipt.eventId, "01945f2c-0000-7000-8000-000000000002")
        XCTAssertEqual(receipt.commitSha256, commitHex)
        XCTAssertEqual(receipt.groupInfoSha256, giHex)
        XCTAssertEqual(receipt.acceptedAt, "2026-12-21T03:00:00.123456Z")
        XCTAssertEqual(receipt.acceptanceContext?["provenance"].string, "bellboy_transition_v1")

        let cursor = try XCTUnwrap(payload.acceptanceCursor)
        XCTAssertEqual(cursor.createdAt, "2026-12-21T03:00:00.123456Z")
        XCTAssertEqual(cursor.eventId, "01945f2c-0000-7000-8000-000000000002")
        XCTAssertEqual(cursor.ordering, "created_at_us_asc_event_id_asc")
        XCTAssertEqual(cursor.visibilityModel, "outbox_eventual")
        XCTAssertEqual(cursor.recommendedOverlapMs, 2000)

        // Legacy payload without B06 fields decodes cleanly with nil receipt/cursor.
        let legacyJSON = #"""
        {
          "channel": {
            "cid": "team:proj:b06-legacy",
            "type": "team",
            "created_at": "2026-12-21T02:00:00Z",
            "updated_at": "2026-12-21T02:00:00Z",
            "mls_enabled": true
          },
          "messages": [],
          "read": []
        }
        """#
        let legacy = try JSONDecoder.default.decode(ChannelPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.externalJoinReceipt)
        XCTAssertNil(legacy.acceptanceCursor)

        // Malformed inline receipt & malformed acceptance_cursor degrade tolerantly to nil so caller falls back to GET /receipt.
        let malformedJSON = #"""
        {
          "channel": {
            "cid": "team:proj:b06-malformed",
            "type": "team",
            "created_at": "2026-12-21T02:00:00Z",
            "updated_at": "2026-12-21T02:00:00Z",
            "mls_enabled": true
          },
          "messages": [],
          "read": [],
          "external_join_receipt": { "version": "not-an-int" },
          "acceptance_cursor": { "created_at": "2026-12-21T03:00:00.123456Z", "event_id": "01945f2c-0000-7000-8000-000000000002", "recommended_overlap_ms": "bad" }
        }
        """#
        let malformed = try JSONDecoder.default.decode(ChannelPayload.self, from: Data(malformedJSON.utf8))
        XCTAssertNil(malformed.externalJoinReceipt)
        XCTAssertNil(malformed.acceptanceCursor)
    }

    // MARK: - 2. Exact Microsecond Overlap Cursor Arithmetic

    func testAcceptanceCursorMicrosecondOverlapArithmeticAndClamping() throws {
        let eventId = "01945f2c-0000-7000-8000-000000000002"
        let zeroId = "00000000-0000-0000-0000-000000000000"

        // Standard 2000ms overlap preserves exact 6-digit microseconds.
        let standard = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-12-21T03:00:00.123456Z",
            eventId: eventId,
            ordering: "created_at_us_asc_event_id_asc",
            visibilityModel: "outbox_eventual",
            recommendedOverlapMs: 2000
        )
        XCTAssertEqual(
            standard.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2026-12-21T02:59:58.123456Z", eventId: zeroId)
        )

        // Default overlap (nil -> 2000ms).
        let defaultOverlap = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-12-21T03:00:00.000001Z",
            eventId: eventId
        )
        XCTAssertEqual(
            defaultOverlap.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2026-12-21T02:59:58.000001Z", eventId: zeroId)
        )

        // Zero overlap and negative overlap clamp to 0ms.
        let zeroOverlap = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-12-21T03:00:00.123456Z",
            eventId: eventId,
            recommendedOverlapMs: 0
        )
        XCTAssertEqual(
            zeroOverlap.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2026-12-21T03:00:00.123456Z", eventId: zeroId)
        )
        let negativeOverlap = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-12-21T03:00:00.123456Z",
            eventId: eventId,
            recommendedOverlapMs: -5000
        )
        XCTAssertEqual(
            negativeOverlap.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2026-12-21T03:00:00.123456Z", eventId: zeroId)
        )

        // Excessive overlap clamps to 60_000ms.
        let hugeOverlap = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-12-21T03:00:00.123456Z",
            eventId: eventId,
            recommendedOverlapMs: 120_000
        )
        XCTAssertEqual(
            hugeOverlap.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2026-12-21T02:59:00.123456Z", eventId: zeroId)
        )

        // Midnight + year rollover & leap-day rollover preserve microseconds cleanly.
        let yearRollover = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-01-01T00:00:01.000007Z",
            eventId: eventId,
            recommendedOverlapMs: 2000
        )
        XCTAssertEqual(
            yearRollover.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2025-12-31T23:59:59.000007Z", eventId: zeroId)
        )
        let leapRollover = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2024-03-01T00:00:00.999999Z",
            eventId: eventId,
            recommendedOverlapMs: 2000
        )
        XCTAssertEqual(
            leapRollover.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2024-02-29T23:59:58.999999Z", eventId: zeroId)
        )

        // Non-Z timezone offset converts cleanly to UTC with exact microseconds.
        let tzOffset = ExternalJoinAcceptanceCursorPayload(
            createdAt: "2026-12-21T10:00:00.654321+07:00",
            eventId: eventId,
            recommendedOverlapMs: 2000
        )
        XCTAssertEqual(
            tzOffset.overlapAnchorCursor(),
            ScopeSyncCursorPayload(createdAt: "2026-12-21T02:59:58.654321Z", eventId: zeroId)
        )

        // Fail closed on invalid event_id, unknown ordering, or unparseable timestamp.
        XCTAssertNil(ExternalJoinAcceptanceCursorPayload(createdAt: "2026-12-21T03:00:00.123456Z", eventId: zeroId).overlapAnchorCursor())
        XCTAssertNil(ExternalJoinAcceptanceCursorPayload(createdAt: "2026-12-21T03:00:00.123456Z", eventId: "not-a-uuid").overlapAnchorCursor())
        XCTAssertNil(ExternalJoinAcceptanceCursorPayload(createdAt: "2026-12-21T03:00:00.123456Z", eventId: eventId, ordering: "unknown").overlapAnchorCursor())
        XCTAssertNil(ExternalJoinAcceptanceCursorPayload(createdAt: "invalid-ts", eventId: eventId).overlapAnchorCursor())
    }

    // MARK: - 3. Strict Inline Receipt Validation Matrix

    func testValidatedInlineReceiptRejectsEveryTamperedField() throws {
        let opId = "01945f2c-0000-7000-8000-000000000001"
        let eventId = "01945f2c-0000-7000-8000-000000000002"
        let cid = "team:proj:b06-validate"
        let commitSha = String(repeating: "c", count: 64)
        let giSha = String(repeating: "d", count: 64)
        let groupId = Data([9, 8, 7, 6, 5, 4, 3, 2])
        let acceptedAtStr = "2026-12-21T03:00:00.123456Z"
        let acceptedAtSec: UInt64 = 1_797_822_000

        func makeContext(
            version: UInt64 = 1,
            provenance: String = "bellboy_transition_v1",
            event: String = eventId,
            contextCid: String = cid,
            generation: UInt64 = 1,
            epoch: UInt64 = 11,
            payloadSha: String = commitSha,
            acceptedAt: UInt64 = acceptedAtSec
        ) -> E2eeArchiveWire {
            .object([
                "version": .uint(version),
                "provenance": .string(provenance),
                "event_id": .string(event),
                "cid": .string(contextCid),
                "group_generation": .uint(generation),
                "epoch": .uint(epoch),
                "payload_sha256": .string(payloadSha),
                "accepted_at": .uint(acceptedAt),
            ])
        }

        func makeReceipt(
            version: Int = 1,
            operationId: String = opId,
            receiptCid: String = cid,
            state: String = "accepted",
            deliveryPending: Bool? = false,
            generation: UInt64? = 1,
            epoch: UInt64? = 11,
            rawGroupId: String? = groupId.base64EncodedString(),
            commitSha256: String? = commitSha,
            giSha256: String? = giSha,
            receiptEventId: String? = eventId,
            acceptedAt: String? = acceptedAtStr,
            context: E2eeArchiveWire? = nil
        ) -> InlineExternalJoinReceiptPayload {
            InlineExternalJoinReceiptPayload(
                version: version,
                operationId: operationId,
                cid: receiptCid,
                state: state,
                deliveryPending: deliveryPending,
                groupGeneration: generation,
                epoch: epoch,
                groupId: rawGroupId,
                commitSha256: commitSha256,
                groupInfoSha256: giSha256,
                eventId: receiptEventId,
                acceptedAt: acceptedAt,
                acceptanceContext: context ?? makeContext(generation: generation ?? 1, epoch: epoch ?? 11)
            )
        }

        let validCursor = ExternalJoinAcceptanceCursorPayload(
            createdAt: acceptedAtStr,
            eventId: eventId,
            ordering: "created_at_us_asc_event_id_asc",
            visibilityModel: "outbox_eventual",
            recommendedOverlapMs: 2000
        )

        func validate(
            _ receipt: InlineExternalJoinReceiptPayload,
            cursor: ExternalJoinAcceptanceCursorPayload? = validCursor,
            expectedGeneration: UInt64 = 1,
            expectedGroupId: Data? = groupId
        ) -> E2eRepository.ValidatedInlineExternalJoinAcceptance? {
            E2eRepository.validatedInlineExternalJoinAcceptance(
                receipt: receipt,
                acceptanceCursor: cursor,
                expectedOperationId: opId,
                expectedCid: cid,
                expectedGeneration: expectedGeneration,
                expectedEpoch: 11,
                expectedGroupId: expectedGroupId,
                expectedCommitSha256: commitSha,
                expectedGroupInfoSha256: giSha
            )
        }

        // Valid gen 1 receipt + cursor -> accepted with exact microsecond overlap anchor.
        let validGen1 = try XCTUnwrap(validate(makeReceipt()))
        XCTAssertEqual(validGen1.eventId, eventId)
        XCTAssertEqual(
            validGen1.initialCursor,
            ScopeSyncCursorPayload(createdAt: "2026-12-21T02:59:58.123456Z", eventId: "00000000-0000-0000-0000-000000000000")
        )

        // Valid gen 0 receipt (group_id = nil) -> accepted.
        let validGen0 = try XCTUnwrap(validate(
            makeReceipt(generation: 0, rawGroupId: nil, context: makeContext(generation: 0)),
            expectedGeneration: 0,
            expectedGroupId: nil
        ))
        XCTAssertEqual(validGen0.initialCursor?.createdAt, "2026-12-21T02:59:58.123456Z")

        // Valid inline receipt with mismatched cursor event_id -> still accepts receipt, falls back to whole-second context cursor.
        let wrongCursor = ExternalJoinAcceptanceCursorPayload(
            createdAt: acceptedAtStr,
            eventId: "01945f2c-0000-7000-8000-000000009999",
            recommendedOverlapMs: 2000
        )
        let fallbackCursorResult = try XCTUnwrap(validate(makeReceipt(), cursor: wrongCursor))
        XCTAssertEqual(fallbackCursorResult.initialCursor?.createdAt, "2026-12-21T03:00:00.000Z")

        // Every tampered / mismatched receipt MUST return nil!
        XCTAssertNil(validate(makeReceipt(version: 2)))
        XCTAssertNil(validate(makeReceipt(state: "rejected")))
        XCTAssertNil(validate(makeReceipt(state: "outcome_unknown")))
        XCTAssertNil(validate(makeReceipt(deliveryPending: true)))
        XCTAssertNil(validate(makeReceipt(operationId: "01945f2c-0000-7000-8000-000000009999")))
        XCTAssertNil(validate(makeReceipt(receiptCid: "team:proj:other")))
        XCTAssertNil(validate(makeReceipt(generation: 2)))
        XCTAssertNil(validate(makeReceipt(epoch: 12)))
        XCTAssertNil(validate(makeReceipt(commitSha256: String(repeating: "0", count: 64))))
        XCTAssertNil(validate(makeReceipt(giSha256: String(repeating: "0", count: 64))))
        XCTAssertNil(validate(makeReceipt(giSha256: nil)))
        XCTAssertNil(validate(makeReceipt(rawGroupId: nil)))
        XCTAssertNil(validate(makeReceipt(rawGroupId: Data([1, 1, 1]).base64EncodedString())))
        XCTAssertNil(validate(makeReceipt(rawGroupId: "!!!not-base64!!!")))
        // Gen 0 MUST reject non-null group_id even if invalid base64!
        XCTAssertNil(validate(
            makeReceipt(generation: 0, rawGroupId: groupId.base64EncodedString(), context: makeContext(generation: 0)),
            expectedGeneration: 0,
            expectedGroupId: nil
        ))
        XCTAssertNil(validate(
            makeReceipt(generation: 0, rawGroupId: "!!!not-base64!!!", context: makeContext(generation: 0)),
            expectedGeneration: 0,
            expectedGroupId: nil
        ))
        XCTAssertNil(validate(makeReceipt(receiptEventId: nil)))
        XCTAssertNil(validate(makeReceipt(receiptEventId: "00000000-0000-0000-0000-000000000000")))
        XCTAssertNil(validate(makeReceipt(receiptEventId: "not-a-uuid")))
        XCTAssertNil(validate(makeReceipt(acceptedAt: "not-a-date")))
        XCTAssertNil(validate(makeReceipt(acceptedAt: "2026-12-21T03:00:05.123456Z"))) // doesn't match acceptance_context.accepted_at
        // Missing or corrupted acceptance_context MUST fail closed!
        let missingCtx = InlineExternalJoinReceiptPayload(
            version: 1,
            operationId: opId,
            cid: cid,
            state: "accepted",
            deliveryPending: false,
            groupGeneration: 1,
            epoch: 11,
            groupId: groupId.base64EncodedString(),
            commitSha256: commitSha,
            groupInfoSha256: giSha,
            eventId: eventId,
            acceptedAt: acceptedAtStr,
            acceptanceContext: nil
        )
        XCTAssertNil(validate(missingCtx))
        XCTAssertNil(validate(makeReceipt(context: makeContext(version: 2))))
        XCTAssertNil(validate(makeReceipt(context: makeContext(provenance: "unknown"))))
        XCTAssertNil(validate(makeReceipt(context: makeContext(event: "01945f2c-0000-7000-8000-000000009999"))))
        XCTAssertNil(validate(makeReceipt(context: makeContext(contextCid: "team:proj:other"))))
        XCTAssertNil(validate(makeReceipt(context: makeContext(generation: 99))))
        XCTAssertNil(validate(makeReceipt(context: makeContext(epoch: 99))))
        XCTAssertNil(validate(makeReceipt(context: makeContext(payloadSha: String(repeating: "f", count: 64)))))
        XCTAssertNil(validate(makeReceipt(context: makeContext(acceptedAt: 0))))
    }

    // MARK: - 4. Happy Path (0 GET /receipt Calls, 0 .receipt Telemetry Spans, Overlap Cursor Seeded)

    func testHappyPathInlineReceiptPerformsZeroReceiptCallsZeroTelemetrySpansAndSeedsServerOverlapCursor() throws {
        let cid = "team:proj:b06-happy"
        let peer = try Peer(cid)
        let f = try makeFixture(cid: cid, peer: peer)
        let commitEventId = "01945f2c-0000-7000-8000-000000000010"
        let acceptedAt = "2026-12-21T03:00:00.123456Z"
        let acceptedAtSec: UInt64 = 1_797_822_000

        f.api.postBehavior = .inlineValid(
            acceptedAt: acceptedAt,
            acceptedAtSec: acceptedAtSec,
            eventId: commitEventId,
            overlapMs: 2000
        )
        f.api.onSubmission = { body in
            let commitBytes = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            _ = try peer.group.processMessage(provider: peer.provider, msg: commitBytes)
            try peer.group.saveState(provider: peer.provider)
            let commitEvent: [String: Any] = [
                "event_id": commitEventId,
                "created_at": acceptedAt,
                "type": "protocol",
                "data": [
                    "type": "external_commit",
                    "epoch": body["epoch"] ?? 1,
                    "group_generation": 0,
                    "created_at": acceptedAt,
                    "commit": body["commit"] ?? "",
                    "device_id": try XCTUnwrap(f.client.currentDeviceId),
                    "user": ["id": self.user, "project_id": "proj"],
                ],
            ]
            f.api.setEvents([commitEvent], scope: cid)
        }

        f.updater.update(channelListQuery: makeBootstrapQuery(), userId: user)
        awaitState(f) { ["done", "partial"].contains(f.repo.sessionProgress.snapshot?.status ?? "") }

        XCTAssertEqual(f.repo.sessionProgress.snapshot?.status, "done")
        XCTAssertEqual(f.repo.sessionProgress.snapshot?.readyChannels, 1)
        XCTAssertEqual(f.api.externalJoinPostCount, 1)
        XCTAssertEqual(f.api.receiptGetCount, 0, "Happy path with valid inline receipt MUST make 0 GET /receipt requests")

        let snap = f.telemetry.snapshot()
        XCTAssertNil(snap.phaseSummary["receipt"], "Happy path MUST emit 0 .receipt startup phase spans")
        XCTAssertEqual(snap.phaseSummary["group_info"]?.count, 1)
        XCTAssertEqual(snap.phaseSummary["external_join"]?.count, 1)

        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cid))
        XCTAssertNil(try E2eeDurableInboxStore(database: f.db).localJoinReceiptProof(accountId: user, scopeCid: cid))

        // Post-join scope_sync MUST still run (acceptance_cursor is NOT an Atomic Watermark!)
        // and MUST use exact microsecond overlap anchor (2026-12-21T03:00:00.123456Z - 2000ms).
        XCTAssertEqual(f.api.scopeSyncCursors.count, 1)
        let firstSyncCursor = try XCTUnwrap(f.api.scopeSyncCursors.first?[cid])
        XCTAssertEqual(firstSyncCursor.createdAt, "2026-12-21T02:59:58.123456Z")
        XCTAssertEqual(firstSyncCursor.eventId, "00000000-0000-0000-0000-000000000000")
    }

    // MARK: - 5. Mismatched Inline Receipt -> Fail-Safe Fallback to GET /receipt

    func testMismatchedInlineReceiptFallsBackToGetReceiptEndpoint() throws {
        struct TamperCase {
            let name: String
            let mutate: (inout [String: Any]) -> Void
        }

        let cases: [TamperCase] = [
            TamperCase(name: "wrong_operation_id") { $0["operation_id"] = "01945f2c-0000-7000-8000-000000009999" },
            TamperCase(name: "wrong_commit_sha256") { $0["commit_sha256"] = String(repeating: "0", count: 64) },
            TamperCase(name: "wrong_group_info_sha256") { $0["group_info_sha256"] = String(repeating: "0", count: 64) },
            TamperCase(name: "wrong_epoch") { $0["epoch"] = 999 },
            TamperCase(name: "wrong_group_generation") { $0["group_generation"] = 7 },
            TamperCase(name: "wrong_cid") { $0["cid"] = "team:proj:wrong-cid" },
            TamperCase(name: "non_null_group_id_on_gen0") { $0["group_id"] = Data([1, 2, 3]).base64EncodedString() },
            TamperCase(name: "state_not_accepted") { $0["state"] = "outcome_unknown" },
            TamperCase(name: "delivery_pending_true") { $0["delivery_pending"] = true },
            TamperCase(name: "corrupt_acceptance_context") {
                var ctx = ($0["acceptance_context"] as? [String: Any]) ?? [:]
                ctx["payload_sha256"] = String(repeating: "f", count: 64)
                $0["acceptance_context"] = ctx
            },
        ]

        for tamperCase in cases {
            let cid = "team:proj:b06-tamper-\(tamperCase.name)"
            let channelId = try ChannelId(cid: cid)
            let peer = try Peer(cid)
            let f = try makeFixture(cid: cid, peer: peer)
            try seedChannelInDB(f, cid: channelId)

            f.api.onSubmission = { body in
                let opId = try XCTUnwrap(body["operation_id"] as? String)
                let commitData = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
                let giData = try XCTUnwrap((body["group_info"] as? String).flatMap { Data(base64Encoded: $0) })
                let epoch = (body["epoch"] as? NSNumber)?.uint64Value ?? 1
                let commitSha = SHA256.hash(data: commitData).map { String(format: "%02x", $0) }.joined()
                let giSha = SHA256.hash(data: giData).map { String(format: "%02x", $0) }.joined()
                let eventId = f.api.defaultCommitEventId
                var receipt: [String: Any] = [
                    "version": 1,
                    "operation_id": opId,
                    "state": "accepted",
                    "cid": cid,
                    "delivery_pending": false,
                    "group_generation": 0,
                    "epoch": epoch,
                    "group_id": NSNull(),
                    "event_id": eventId,
                    "commit_sha256": commitSha,
                    "group_info_sha256": giSha,
                    "accepted_at": "2026-12-21T03:00:00.123456Z",
                    "acceptance_context": [
                        "version": 1,
                        "event_id": eventId,
                        "cid": cid,
                        "group_generation": 0,
                        "epoch": epoch,
                        "accepted_at": 1_797_822_000,
                        "payload_sha256": commitSha,
                        "provenance": "bellboy_transition_v1",
                    ],
                ]
                tamperCase.mutate(&receipt)
                f.api.lock.lock()
                f.api.postBehavior = .inlineCustom(receiptJSON: receipt, cursorJSON: nil)
                f.api.lock.unlock()
            }

            // Override behavior right inside externalJoin by pre-queueing after onSubmission runs!
            // Note: onSubmission runs before postBehavior is read in B06MockAPIClient.
            let joinExp = expectation(description: "tamper fallback \(tamperCase.name)")
            f.repo.externalJoinChannel(cid: channelId) { error in
                XCTAssertNil(error, "Case \(tamperCase.name) should fall back cleanly to GET /receipt: \(String(describing: error))")
                joinExp.fulfill()
            }
            wait(for: [joinExp], timeout: 10)

            XCTAssertEqual(f.api.externalJoinPostCount, 1, "Case \(tamperCase.name) must not submit a 2nd External Commit")
            XCTAssertEqual(f.api.receiptGetCount, 1, "Case \(tamperCase.name) MUST reject inline receipt and fall back to GET /receipt")
            XCTAssertEqual(f.telemetry.snapshot().phaseSummary["receipt"]?.count, 1, "Case \(tamperCase.name) should record 1 fallback .receipt span")
            XCTAssertTrue(f.client.isGroupLoaded(cid: cid))
        }

        // Fail-closed: if BOTH inline receipt AND fallback GET /receipt are mismatched,
        // candidate MUST NOT be activated.
        let failClosedCid = "team:proj:b06-tamper-both-invalid"
        let failClosedId = try ChannelId(cid: failClosedCid)
        let failClosedPeer = try Peer(failClosedCid)
        let failClosedFixture = try makeFixture(cid: failClosedCid, peer: failClosedPeer)
        try seedChannelInDB(failClosedFixture, cid: failClosedId)
        failClosedFixture.api.postBehavior = .inlineCustom(
            receiptJSON: [
                "version": 1,
                "operation_id": "01945f2c-0000-7000-8000-000000009999",
                "state": "accepted",
                "cid": failClosedCid,
                "commit_sha256": String(repeating: "0", count: 64),
            ],
            cursorJSON: nil
        )
        failClosedFixture.api.receiptOverride = { opId, _ in
            .success([
                "version": 1,
                "operation_id": opId,
                "cid": failClosedCid,
                "state": "accepted",
                "group_generation": 0,
                "epoch": 1,
                "commit_sha256": String(repeating: "0", count: 64),
                "group_info_sha256": String(repeating: "0", count: 64),
                "event_id": "01945f2c-0000-7000-8000-000000000002",
            ])
        }
        let failClosedExp = expectation(description: "fail closed when both inline and fallback receipt mismatch")
        failClosedFixture.repo.externalJoinChannel(cid: failClosedId) { error in
            XCTAssertNotNil(error, "Unverified/mismatched receipt MUST fail closed")
            failClosedExp.fulfill()
        }
        wait(for: [failClosedExp], timeout: 10)
        XCTAssertEqual(failClosedFixture.api.externalJoinPostCount, 1)
        XCTAssertEqual(failClosedFixture.api.receiptGetCount, 1)
        XCTAssertFalse(failClosedFixture.client.isGroupLoaded(cid: failClosedCid))
    }

    // MARK: - 6. Unknown Outcome (timeout / 5xx / 503 / 202) & Crash-Resumed Candidate (!freshlyPrepared)

    func testUnknownOutcomesReconcileViaGetReceiptWithZeroDuplicateExternalCommit() throws {
        let behaviors: [(name: String, behavior: PostBehavior)] = [
            ("timeout", .failure(URLError(.timedOut))),
            ("network_drop", .failure(URLError(.networkConnectionLost))),
            ("http_500", .failure(ErmisApiError(type: .internalServerError, statusCode: 500, message: "internal error"))),
            ("http_503_transition_pending", .failure(ErmisApiError(type: .serviceUnavailable, statusCode: 503, message: "mls_transition_pending"))),
            ("http_202_pending_body", .raw202Body(Data(#"{"status":"pending"}"#.utf8))),
        ]

        for entry in behaviors {
            let cid = "team:proj:b06-unknown-\(entry.name)"
            let channelId = try ChannelId(cid: cid)
            let peer = try Peer(cid)
            let f = try makeFixture(cid: cid, peer: peer)
            try seedChannelInDB(f, cid: channelId)
            f.api.postBehavior = entry.behavior

            let joinExp = expectation(description: "reconcile \(entry.name)")
            f.repo.externalJoinChannel(cid: channelId) { error in
                XCTAssertNil(error, "Case \(entry.name) should reconcile accepted via GET /receipt: \(String(describing: error))")
                joinExp.fulfill()
            }
            wait(for: [joinExp], timeout: 10)

            XCTAssertEqual(f.api.externalJoinPostCount, 1, "Case \(entry.name) must NEVER create a 2nd External Commit")
            XCTAssertEqual(f.api.receiptGetCount, 1, "Case \(entry.name) MUST reconcile via GET /receipt")
            XCTAssertTrue(f.client.isGroupLoaded(cid: cid))
            XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cid))
        }
    }

    func testCrashResumedCandidateAlwaysQueriesPreSendGetReceiptAndNeverSubmitsDuplicateCommit() throws {
        let cid = "team:proj:b06-crash-resume"
        let channelId = try ChannelId(cid: cid)
        let peer = try Peer(cid)
        let f = try makeFixture(cid: cid, peer: peer)
        try seedChannelInDB(f, cid: channelId)

        // Attempt 1: POST times out AND post-POST GET /receipt ALSO fails with network drop,
        // simulating a crash/interruption after server committed the ExternalCommit.
        f.api.postBehavior = .failure(URLError(.timedOut))
        f.api.receiptOverride = { _, _ in .failure(URLError(.notConnectedToInternet)) }

        let firstExp = expectation(description: "first attempt fails ambiguously")
        f.repo.externalJoinChannel(cid: channelId) { error in
            XCTAssertNotNil(error)
            firstExp.fulfill()
        }
        wait(for: [firstExp], timeout: 10)

        XCTAssertEqual(f.api.externalJoinPostCount, 1)
        XCTAssertEqual(f.api.receiptGetCount, 1)
        let persistedMarker = try XCTUnwrap(f.client.loadPendingGenerationJoin(cid: cid))
        XCTAssertNotNil(persistedMarker.externalJoinBody, "Candidate checkpoint must remain persisted after ambiguous outcome")
        XCTAssertFalse(f.client.isGroupLoaded(cid: cid))

        // Attempt 2 (crash-resumed via recoverExternalJoinIfNeeded with freshlyPrepared == false):
        // Server has already accepted Attempt 1. Client MUST query pre-send GET /receipt FIRST
        // and settle immediately with 0 duplicate POST /external_join calls!
        f.api.receiptOverride = nil

        let resumeExp = expectation(description: "crash-resumed candidate reconciles via pre-send receipt")
        f.repo.externalJoinChannel(cid: channelId) { error in
            XCTAssertNil(error, "Crash-resumed join should settle cleanly from pre-send GET /receipt: \(String(describing: error))")
            resumeExp.fulfill()
        }
        wait(for: [resumeExp], timeout: 10)

        XCTAssertEqual(f.api.externalJoinPostCount, 1, "Crash-resumed candidate MUST NOT re-POST when pre-send GET /receipt reports accepted")
        XCTAssertEqual(f.api.receiptGetCount, 2, "Crash-resumed candidate MUST query pre-send GET /receipt before any POST")
        XCTAssertTrue(f.client.isGroupLoaded(cid: cid))
        XCTAssertNil(f.client.loadPendingGenerationJoin(cid: cid))
    }

    // MARK: - 7. Concurrent Commit + Outbox Lag + Skewed Local Clock + Dedup (0 Lost Events)

    func testConcurrentCommitAndOutboxLagWithSkewedLocalClockLosesZeroEvents() throws {
        let cid = "team:proj:b06-concurrent-skew"
        let peer = try Peer(cid)
        let f = try makeFixture(cid: cid, peer: peer, memberCreatedAt: "2026-11-19T00:00:00Z")

        // Simulate severe local clock skew: server time is 3 hours AHEAD of local Date().
        // (Old Date().timeIntervalSince1970 + 300 check would have rejected this valid server cursor!)
        let skewedServerSec = UInt64(Date().timeIntervalSince1970) + 10_800
        let commitTotalMicros = Int64(skewedServerSec) * 1_000_000 + 654_321
        let commitCreatedAt = try XCTUnwrap(ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: commitTotalMicros))
        let expectedOverlapAnchor = try XCTUnwrap(
            ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: commitTotalMicros - 2_000_000)
        )
        // Concurrent event created 500ms BEFORE ExternalCommit timestamp (within 2000ms overlap window,
        // e.g. outbox lag / multi-node skew) and concurrent peer commit + messages right AFTER.
        let concurrentCommitAt = try XCTUnwrap(
            ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: commitTotalMicros + 150_000)
        )
        let message1At = try XCTUnwrap(
            ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: commitTotalMicros + 300_000)
        )
        let message2At = try XCTUnwrap(
            ScopeSyncCursorPayload.formatRFC3339Micros(totalMicros: commitTotalMicros + 500_000)
        )

        let commitEventId = "01945f2c-0000-7000-8000-000000000020"
        let peerCommitEventId = "01945f2c-0000-7000-8000-000000000021"
        let msg1Id = "01945f2c-0000-7000-8000-000000000022"
        let msg2Id = "01945f2c-0000-7000-8000-000000000023"
        var msg1Envelope: [String: Any] = [:]

        f.api.postBehavior = .inlineValid(
            acceptedAt: commitCreatedAt,
            acceptedAtSec: skewedServerSec,
            eventId: commitEventId,
            overlapMs: 2000
        )
        f.api.onSubmission = { body in
            let commitBytes = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            // 1. Peer merges our ExternalCommit -> epoch N+1.
            _ = try peer.group.processMessage(provider: peer.provider, msg: commitBytes)
            try peer.group.saveState(provider: peer.provider)
            let joinEpoch = peer.group.epoch()

            let ownJoinEvent: [String: Any] = [
                "event_id": commitEventId,
                "created_at": commitCreatedAt,
                "type": "protocol",
                "data": [
                    "type": "external_commit",
                    "epoch": joinEpoch,
                    "group_generation": 0,
                    "created_at": commitCreatedAt,
                    "commit": body["commit"] ?? "",
                    "device_id": try XCTUnwrap(f.client.currentDeviceId),
                    "user": ["id": self.user, "project_id": "proj"],
                ],
            ]

            // 2. Peer immediately performs a concurrent commit (epoch N+2) + sends two messages.
            let peerUpdate = try peer.group.selfUpdate(provider: peer.provider, sender: peer.identity)
            try peer.group.mergePendingCommit(provider: peer.provider)
            try peer.group.saveState(provider: peer.provider)
            let peerCommitEvent: [String: Any] = [
                "event_id": peerCommitEventId,
                "created_at": concurrentCommitAt,
                "type": "protocol",
                "data": [
                    "type": "commit",
                    "epoch": peer.group.epoch(),
                    "group_generation": 0,
                    "created_at": concurrentCommitAt,
                    "commit": peerUpdate.commit.base64EncodedString(),
                    "device_id": "peer-device",
                    "user": ["id": "b06-peer", "project_id": "proj"],
                ],
            ]
            msg1Envelope = try peer.message(msg1Id, at: message1At, text: "concurrent-msg-1-after-join")
            let msg2Envelope = try peer.message(msg2Id, at: message2At, text: "concurrent-msg-2-after-outbox-lag")

            f.api.setEvents([ownJoinEvent, peerCommitEvent, msg1Envelope, msg2Envelope], scope: cid)
        }

        f.updater.update(channelListQuery: makeBootstrapQuery(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "done" }
        awaitState(f) { self.hasPlaintext(f, id: msg1Id, text: "concurrent-msg-1-after-join") }
        awaitState(f) { self.hasPlaintext(f, id: msg2Id, text: "concurrent-msg-2-after-outbox-lag") }

        // Verify 0 GET /receipt calls on happy path + exact skewed-clock microsecond overlap cursor!
        XCTAssertEqual(f.api.receiptGetCount, 0)
        XCTAssertNil(f.telemetry.snapshot().phaseSummary["receipt"])
        let requestedCursor = try XCTUnwrap(f.api.scopeSyncCursors.first?[cid])
        XCTAssertEqual(requestedCursor.createdAt, expectedOverlapAnchor, "Must anchor strictly from server acceptance_cursor - 2000ms despite 3h local clock skew")
        XCTAssertEqual(requestedCursor.eventId, "00000000-0000-0000-0000-000000000000")
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())

        // Duplicate WS delivery of msg1 MUST be deduplicated cleanly without error or state corruption.
        try injectSocketMessage(msg1Envelope, cid: cid, into: f)
        XCTAssertTrue(hasPlaintext(f, id: msg1Id, text: "concurrent-msg-1-after-join"))
        XCTAssertTrue(hasPlaintext(f, id: msg2Id, text: "concurrent-msg-2-after-outbox-lag"))
    }

    // MARK: - 8. Backward Compatibility (Old BE Omitting inline receipt & acceptance_cursor)

    func testBackwardCompatibilityOldBackendWithoutInlineReceiptOrAcceptanceCursor() throws {
        let cid = "team:proj:b06-old-be"
        let peer = try Peer(cid)
        let f = try makeFixture(cid: cid, peer: peer)
        let acceptedAtSec: UInt64 = 1_797_822_000 // 2026-12-21T03:00:00Z
        let commitTime = "2026-12-21T03:00:00.250000Z"

        f.api.postBehavior = .legacyNoInlineFields
        f.api.receiptAcceptedAtSec = acceptedAtSec
        f.api.onSubmission = { body in
            let commitBytes = try XCTUnwrap((body["commit"] as? String).flatMap { Data(base64Encoded: $0) })
            _ = try peer.group.processMessage(provider: peer.provider, msg: commitBytes)
            try peer.group.saveState(provider: peer.provider)
            let commitEvent: [String: Any] = [
                "event_id": f.api.defaultCommitEventId,
                "created_at": commitTime,
                "type": "protocol",
                "data": [
                    "type": "external_commit",
                    "epoch": body["epoch"] ?? 1,
                    "group_generation": 0,
                    "created_at": commitTime,
                    "commit": body["commit"] ?? "",
                    "device_id": try XCTUnwrap(f.client.currentDeviceId),
                    "user": ["id": self.user, "project_id": "proj"],
                ],
            ]
            f.api.setEvents([commitEvent], scope: cid)
        }

        f.updater.update(channelListQuery: makeBootstrapQuery(), userId: user)
        awaitState(f) { f.repo.sessionProgress.snapshot?.status == "done" }

        XCTAssertEqual(f.api.externalJoinPostCount, 1)
        XCTAssertEqual(f.api.receiptGetCount, 1, "Old BE omitting inline receipt MUST fall back cleanly to 1 post-POST GET /receipt")
        XCTAssertEqual(f.telemetry.snapshot().phaseSummary["receipt"]?.count, 1)
        XCTAssertEqual(try f.client.loadGroup(with: cid).epoch(), peer.group.epoch())

        // Falls back cleanly to whole-second acceptance_context.accepted_at anchor!
        let firstSyncCursor = try XCTUnwrap(f.api.scopeSyncCursors.first?[cid])
        XCTAssertEqual(firstSyncCursor.createdAt, "2026-12-21T03:00:00.000Z")
        XCTAssertEqual(firstSyncCursor.eventId, "00000000-0000-0000-0000-000000000000")
    }
}
