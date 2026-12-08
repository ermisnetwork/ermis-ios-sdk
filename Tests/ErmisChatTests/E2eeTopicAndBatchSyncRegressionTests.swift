import CoreData
import CryptoKit
import XCTest
import open_mls_ios
@testable import ErmisChat

/// Regression tests for:
/// - BUG-IOS-TOPIC-ATT-01: sub-topic `topic:` attachment AAD decrypt inside parent `team:` scope
/// - BUG-IOS-PREJOIN-EDIT-01: pre-join encrypted `message.updated` while `!isGroupLoaded` classifies as `.pendingGroup`
/// - BUG-IOS-CHANNELDTO-WS-01: `ChannelDTO.loadOrCreate` populates required non-optional attributes
/// - Batch offline sync drain: contiguous decryptable `.application` run (35 msgs including sub-topic attachment)
///   advances `applyCursor`, persists plaintext & OpenMLS state cleanly in batch transactions.
final class E2eeTopicAndBatchSyncRegressionTests: XCTestCase {
    private final class SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private func makeFixture(
        parentCidString: String,
        topicCidString: String,
        createGroup: Bool
    ) throws -> (
        parentCid: ChannelId,
        topicCid: ChannelId,
        database: DatabaseContainer,
        mlsClient: MlsClient,
        e2e: E2eRepository,
        store: E2eeDurableInboxStore,
        aliceProvider: Provider,
        aliceIdentity: Identity,
        aliceGroup: Group?,
        cleanup: () -> Void
    ) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ios-topic-batch-\(UUID().uuidString)")
        let suite = "ios-topic-batch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: SecureStore())
        let mlsClient = MlsClient(
            storageFolderURL: root,
            deviceIdStore: deviceStore,
            userDefaults: defaults,
            importLegacyStorage: false
        )
        try mlsClient.setup(with: "bob")

        let parentCid = try ChannelId(cid: parentCidString)
        let topicCid = try ChannelId(cid: topicCidString)

        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        try database.writeAndWait { session in
            guard let ctx = session as? NSManagedObjectContext else { return }
            let parent = ChannelDTO.loadOrCreate(cid: parentCid, context: ctx, cache: nil)
            parent.mlsEnabled = true
            let topic = ChannelDTO.loadOrCreate(cid: topicCid, context: ctx, cache: nil)
            topic.parentcid = parentCid.rawValue
            topic.parent = parent
            topic.mlsEnabled = true
            topic.e2eeGroupId = parentCid.rawValue
        }

        let aliceProvider = Provider()
        let aliceIdentity = try Identity(provider: aliceProvider, userId: "alice")
        var aliceGroup: Group?
        if createGroup {
            let group = try Group.createWithCid(provider: aliceProvider, founder: aliceIdentity, cid: parentCid.rawValue)
            let bobProvider = try XCTUnwrap(mlsClient.provider)
            let bobIdentity = try XCTUnwrap(mlsClient.identity)
            let bobKp = try bobIdentity.keyPackage(provider: bobProvider)
            let bundle = try group.addMembers(provider: aliceProvider, sender: aliceIdentity, newMembers: [bobKp])
            try group.mergePendingCommit(provider: aliceProvider)
            try group.saveState(provider: aliceProvider)
            let tree = try group.exportRatchetTree()
            let welcome = try XCTUnwrap(bundle.welcome)
            let bobGroup = try Group.joinWithWelcome(
                provider: bobProvider,
                welcome: welcome,
                ratchetTree: tree
            )
            try bobGroup.saveState(provider: bobProvider)
            aliceGroup = group
        }

        let base = try XCTUnwrap(URL(string: "https://topic-batch.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: base, authURL: base, stickerURL: base, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = APIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        let events = EventNotificationCenter(database: database)
        let e2e = E2eRepository(database: database, eventNotificationCenter: events, mlsClient: mlsClient, apiClient: api)
        let store = E2eeDurableInboxStore(database: database)

        return (
            parentCid,
            topicCid,
            database,
            mlsClient,
            e2e,
            store,
            aliceProvider,
            aliceIdentity,
            aliceGroup,
            {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: root)
            }
        )
    }

    private func waitForPendingDrain(
        store: E2eeDurableInboxStore,
        accountId: String,
        scopeCid: String,
        timeout: TimeInterval = 10
    ) throws {
        let drained = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty) == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [drained], timeout: timeout), .completed)
    }

    func testChannelDTOLoadOrCreatePopulatesRequiredAttributesForSave() throws {
        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let cid = try ChannelId(cid: "team:project:fresh-dto-\(UUID().uuidString)")
        try database.writeAndWait { session in
            guard let ctx = session as? NSManagedObjectContext else { return }
            let dto = ChannelDTO.loadOrCreate(cid: cid, context: ctx, cache: nil)
            XCTAssertEqual(dto.cid, cid.rawValue)
            XCTAssertEqual(dto.typeRawValue, cid.type.rawValue)
            XCTAssertNotNil(dto.createdAt)
            XCTAssertNotNil(dto.updatedAt)
            XCTAssertNotNil(dto.defaultSortingAt)
            try ctx.save()
        }
    }

    func testSubTopicAttachmentDecryptsAndBatchSyncDrainsFortyMessagesCleanly() throws {
        let suffix = UUID().uuidString.lowercased()
        let f = try makeFixture(
            parentCidString: "team:project:parent-\(suffix)",
            topicCidString: "topic:project:sub-\(suffix)",
            createGroup: true
        )
        defer { f.cleanup() }
        let aliceGroup = try XCTUnwrap(f.aliceGroup)

        var envelopes: [E2eSyncEventEnvelope] = []
        let subTopicAttachmentMsgId = UUID().uuidString.lowercased()
        let attachmentId = UUID().uuidString.lowercased()

        // Create 40 contiguous encrypted messages: 39 regular parent/topic messages + 1 sub-topic attachment with AAD bound to topicCid.
        for idx in 0..<40 {
            let isTopicAttachment = (idx == 15)
            let msgId = isTopicAttachment ? subTopicAttachmentMsgId : UUID().uuidString.lowercased()
            let targetCid = isTopicAttachment ? f.topicCid : f.parentCid
            let eventId = UUID().uuidString.lowercased()
            let sec = String(format: "%02d", idx)
            let createdAt = "2026-12-08T01:00:\(sec).000000Z"

            let ciphertext: Data
            var dataDict: [String: Any] = [
                "id": msgId,
                "cid": targetCid.rawValue,
                "type": "regular",
                "content_type": "mls",
                "mls_epoch": 1,
                "created_at": createdAt
            ]

            if isTopicAttachment {
                let aad = try E2eeMessageAADV1(
                    cid: targetCid.rawValue,
                    e2eeGroupId: f.parentCid.rawValue,
                    messageId: msgId,
                    attachmentIds: [attachmentId]
                ).encoded()
                let asset = E2eeAttachmentManifestAssetV1(
                    assetId: UUID().uuidString.lowercased(),
                    kind: .original,
                    cipherSize: UInt64(E2eeAttachmentFrameCryptoV1.emptyCiphertextSize),
                    cipherSha256: String(repeating: "a", count: 64),
                    frameSize: UInt32(E2eeAttachmentFrameCryptoV1.defaultFrameSize),
                    contentKey: Data(repeating: 7, count: 32).base64EncodedString(),
                    noncePrefix: Data(repeating: 9, count: 8).base64EncodedString(),
                    plaintextSize: 0,
                    plaintextSha256: String(repeating: "b", count: 64),
                    display: ["name": .string("topic-photo.png"), "mime_type": .string("image/png")]
                )
                let manifest = E2eeAttachmentManifestV1(attachmentId: attachmentId, assets: [asset])
                let payload = E2ePayload(text: "sub-topic image caption", attachments: [], e2eeAttachments: [manifest], stickerUrl: nil)
                let plaintext = try JSONEncoder.default.encode(payload)
                ciphertext = try aliceGroup.createMessageWithAad(
                    provider: f.aliceProvider,
                    sender: f.aliceIdentity,
                    plaintext: plaintext,
                    aad: aad
                )
                dataDict["e2ee_attachment_ids"] = [attachmentId]
            } else {
                let plaintext = Data("{\"text\":\"batch-msg-\(idx)\"}".utf8)
                ciphertext = try aliceGroup.createMessage(
                    provider: f.aliceProvider,
                    sender: f.aliceIdentity,
                    plaintext: plaintext
                )
            }
            dataDict["mls_ciphertext"] = Array(ciphertext)

            let envDict: [String: Any] = [
                "event_id": eventId,
                "created_at": createdAt,
                "type": "application",
                "data": dataDict
            ]
            let raw = try JSONSerialization.data(withJSONObject: envDict, options: [.sortedKeys])
            envelopes.append(try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: raw))
        }

        let last = try XCTUnwrap(envelopes.last)
        let cursor = ScopeSyncCursorPayload(createdAt: last.createdAtRaw, eventId: last.eventId)
        _ = try f.store.persistPage(
            accountId: "bob",
            scopeCid: f.parentCid.rawValue,
            events: envelopes,
            hasMore: false,
            nextCursor: cursor
        )

        f.e2e.scheduleDurableDrain(cid: f.parentCid, cidString: f.parentCid.rawValue)
        try waitForPendingDrain(store: f.store, accountId: "bob", scopeCid: f.parentCid.rawValue)

        // Verify all 40 messages decrypted and sub-topic attachment message decrypted with exact text + attachment.
        XCTAssertEqual(try f.store.applyCursor(accountId: "bob", scopeCid: f.parentCid.rawValue), cursor)
        try f.database.writeAndWait { session in
            guard let ctx = session as? NSManagedObjectContext else { return }
            let req = NSFetchRequest<MessageDecryptDTO>(entityName: MessageDecryptDTO.entityName)
            let rows = try ctx.fetch(req)
            XCTAssertEqual(rows.count, 40)
            let attRow = try XCTUnwrap(rows.first(where: { $0.messageId == subTopicAttachmentMsgId }))
            let decoded = try attRow.asPayload()
            XCTAssertEqual(decoded.text, "sub-topic image caption")
            XCTAssertEqual(decoded.e2eeAttachments.first?.attachmentId, attachmentId)
        }
    }

    func testPreJoinEncryptedMessageUpdatedWhileGroupNotLoadedDoesNotStallScope() throws {
        let suffix = UUID().uuidString.lowercased()
        let f = try makeFixture(
            parentCidString: "team:project:prejoin-\(suffix)",
            topicCidString: "topic:project:prejoin-sub-\(suffix)",
            createGroup: false
        )
        defer { f.cleanup() }
        XCTAssertFalse(f.mlsClient.isGroupLoaded(cid: f.parentCid.rawValue))

        let eventId = UUID().uuidString.lowercased()
        let createdAt = "2026-12-08T01:10:00.000000Z"
        let envDict: [String: Any] = [
            "event_id": eventId,
            "cid": f.parentCid.rawValue,
            "created_at": createdAt,
            "type": "message_updated",
            "data": [
                "cid": f.topicCid.rawValue,
                "sender": ["id": "alice", "project_id": "project"],
                "created_at": createdAt,
                "message": [
                    "id": UUID().uuidString.lowercased(),
                    "cid": f.topicCid.rawValue,
                    "type": "regular",
                    "text": "",
                    "mls_ciphertext": "AQIDBA==",
                    "mls_epoch": 1,
                    "user": ["id": "alice", "project_id": "project"],
                    "created_at": createdAt,
                    "updated_at": createdAt
                ]
            ]
        ]
        let raw = try JSONSerialization.data(withJSONObject: envDict, options: [.sortedKeys])
        let env = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: raw)
        let cursor = ScopeSyncCursorPayload(createdAt: env.createdAtRaw, eventId: env.eventId)

        _ = try f.store.persistPage(
            accountId: "bob",
            scopeCid: f.parentCid.rawValue,
            events: [env],
            hasMore: false,
            nextCursor: cursor
        )

        f.e2e.scheduleDurableDrain(cid: f.parentCid, cidString: f.parentCid.rawValue)
        try waitForPendingDrain(store: f.store, accountId: "bob", scopeCid: f.parentCid.rawValue)

        XCTAssertEqual(try f.store.applyCursor(accountId: "bob", scopeCid: f.parentCid.rawValue), cursor)
    }

    func testForeignSubTopicPreviewSelfHealsAndMessagePinRoutesToTopic() throws {
        let suffix = UUID().uuidString.lowercased()
        let f = try makeFixture(
            parentCidString: "team:project:general-heal-\(suffix)",
            topicCidString: "topic:project:sub-heal-\(suffix)",
            createGroup: true
        )
        defer { f.cleanup() }

        let subMsgId = UUID().uuidString.lowercased()
        let createdAt = "2026-12-08T01:07:00.000000Z"

        // 1. Simulate poisoned Core Data state where a sub-topic edit was previously attached to General.previewMessage.
        try f.database.writeAndWait { session in
            guard let ctx = session as? NSManagedObjectContext else { return }
            let parent = try XCTUnwrap(ChannelDTO.load(cid: f.parentCid, context: ctx))
            let topic = try XCTUnwrap(ChannelDTO.load(cid: f.topicCid, context: ctx))
            let msgJSON: [String: Any] = [
                "id": subMsgId,
                "cid": f.topicCid.rawValue,
                "type": "regular",
                "text": "T2S2-R1-0499-EDIT-FINAL-IOS",
                "user": ["id": "alice", "project_id": "project"],
                "created_at": createdAt,
                "updated_at": createdAt
            ]
            let payload = try JSONDecoder.default.decode(
                MessagePayload.self,
                from: JSONSerialization.data(withJSONObject: msgJSON)
            )
            // Poison: save under parent channel while payload.cid is topicCid.
            let poisoned = try session.saveMessage(payload: payload, channelDTO: parent, syncOwnReactions: false, cache: nil)
            parent.previewMessage = poisoned

            // Even before any refresh, asModel() must NOT leak foreign sub-topic preview onto General.
            XCTAssertNil(try parent.asModel().previewMessage)
            // And preview(for: parentCid) must filter out mismatched msg.cid != parentCid.
            XCTAssertNil(MessageDTO.preview(for: f.parentCid.rawValue, context: ctx))

            // When the message is later saved into its real sub-topic, General.previewMessage must be cleared cleanly.
            _ = try session.saveMessage(payload: payload, channelDTO: topic, syncOwnReactions: false, cache: nil)
            XCTAssertEqual(poisoned.channel?.cid, f.topicCid.rawValue)
            XCTAssertNil(parent.previewMessage)
        }

        // 2. Verify message_pin sync event inside parent scope routes to topicCid (never General).
        let pinEventId = UUID().uuidString.lowercased()
        let pinMsgId = UUID().uuidString.lowercased()
        let pinCreatedAt = "2026-12-08T03:30:00.000000Z"
        let pinEnvDict: [String: Any] = [
            "event_id": pinEventId,
            "cid": f.topicCid.rawValue,
            "created_at": pinCreatedAt,
            "type": "message_pin",
            "data": [
                "action": "message.pinned",
                "sender": ["id": "alice", "project_id": "project"],
                "created_at": pinCreatedAt,
                "message": [
                    "id": pinMsgId,
                    "cid": f.topicCid.rawValue,
                    "type": "regular",
                    "text": "Pinned in sub-topic",
                    "user": ["id": "alice", "project_id": "project"],
                    "created_at": pinCreatedAt,
                    "updated_at": pinCreatedAt,
                    "pinned_at": pinCreatedAt
                ]
            ]
        ]
        let pinEnv = try JSONDecoder.default.decode(
            E2eSyncEventEnvelope.self,
            from: JSONSerialization.data(withJSONObject: pinEnvDict, options: [.sortedKeys])
        )
        let pinCursor = ScopeSyncCursorPayload(createdAt: pinEnv.createdAtRaw, eventId: pinEnv.eventId)
        _ = try f.store.persistPage(
            accountId: "bob",
            scopeCid: f.parentCid.rawValue,
            events: [pinEnv],
            hasMore: false,
            nextCursor: pinCursor
        )
        f.e2e.scheduleDurableDrain(cid: f.parentCid, cidString: f.parentCid.rawValue)
        try waitForPendingDrain(store: f.store, accountId: "bob", scopeCid: f.parentCid.rawValue)

        try f.database.writeAndWait { session in
            let pinnedRow = try XCTUnwrap(session.message(id: pinMsgId))
            XCTAssertEqual(pinnedRow.channel?.cid, f.topicCid.rawValue)
            let parent = try XCTUnwrap(session.channel(cid: f.parentCid))
            XCTAssertNil(parent.previewMessage)
        }
    }
}
