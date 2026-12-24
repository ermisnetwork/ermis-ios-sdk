import CoreData
import XCTest
import open_mls_ios
@testable import ErmisChat

/// Regression tests for ios-016:
/// - Offline E2EE group sends must stay `.sealed` (`requiresReconcile == false`) and `.sending`,
///   never get trapped on `/message/reconcile` (503), and auto-deliver via `POST /message`
///   when network/WebSocket reconnects or after app kill/reopen.
/// - Offline non-E2EE DM sends must be preserved (never deleted) on `rescueMessagesStuckInSending`
///   and auto-deliver with their exact message ID after reconnect or kill/reopen.
final class OfflineMessageRecoveryRegressionTests: XCTestCase {
    private final class SecureStore: MlsDeviceIdSecureStoring {
        var values: [UserId: String] = [:]
        func load(userId: UserId) throws -> String? { values[userId] }
        func save(deviceId: String, userId: UserId) throws { values[userId] = deviceId }
        func remove(userId: UserId) throws { values.removeValue(forKey: userId) }
    }

    private final class OfflineSwitchAPIClient: APIClient {
        private let lock = NSLock()
        var isOnline = false
        var deviceId: String = ""
        var cidString: String = ""
        var nextSeq: Int = 1
        var paths: [String] = []
        var acceptedMessages: [String: [String: Any]] = [:]

        override func request<Response: Decodable>(
            endpoint: Endpoint<Response>,
            completion: @escaping (Result<Response, Error>) -> Void
        ) {
            let path = endpoint.path.value
            let isMessageEndpoint = path.hasSuffix("/message") || path.hasSuffix("/message/reconcile")
            guard isMessageEndpoint else {
                completion(.failure(URLError(.cancelled)))
                return
            }

            lock.lock()
            let online = isOnline
            paths.append(path)
            lock.unlock()

            guard online else {
                completion(.failure(URLError(.notConnectedToInternet)))
                return
            }

            if path.hasSuffix("/message/reconcile") {
                completion(.failure(ErmisApiError(
                    type: .serviceUnavailable,
                    statusCode: 503,
                    message: "Message delivery unknown"
                )))
                return
            }

            do {
                try endpoint.localMlsGuard?()
                let bodyData: Data
                if let raw = endpoint.body as? Data {
                    bodyData = raw
                } else if let encodable = endpoint.body {
                    bodyData = try JSONEncoder.ermis.encode(AnyEncodableBox(encodable))
                } else {
                    throw ClientError.Unexpected("Missing request body")
                }

                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
                let messageObj = (json["message"] as? [String: Any]) ?? json
                let messageId = try XCTUnwrap(messageObj["id"] as? String)
                let text = (messageObj["text"] as? String) ?? ""

                lock.lock()
                let seq = nextSeq
                nextSeq += 1
                let sendingDeviceId = deviceId
                let targetCid = cidString
                lock.unlock()

                var responseMessage: [String: Any] = [
                    "id": messageId,
                    "cid": targetCid,
                    "type": "regular",
                    "text": text,
                    "user": ["id": "sender-a", "project_id": "project", "name": "Sender A"],
                    "device_id": sendingDeviceId,
                    "msg_seq": seq,
                    "last_event_seq": seq,
                    "created_at": "2026-12-05T07:35:00.000Z",
                    "updated_at": "2026-12-05T07:35:00.000Z"
                ]
                if let cipher = messageObj["mls_ciphertext"] {
                    responseMessage["mls_ciphertext"] = cipher
                }
                if let epoch = messageObj["mls_epoch"] {
                    responseMessage["mls_epoch"] = epoch
                }
                if let gen = messageObj["group_generation"] {
                    responseMessage["group_generation"] = gen
                }
                if let groupId = messageObj["e2ee_group_id"] {
                    responseMessage["e2ee_group_id"] = groupId
                }

                lock.lock()
                acceptedMessages[messageId] = responseMessage
                lock.unlock()

                let boxed = try JSONSerialization.data(withJSONObject: ["message": responseMessage])
                completion(.success(try JSONDecoder.ermis.decode(Response.self, from: boxed)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private struct AnyEncodableBox: Encodable {
        let base: Encodable
        init(_ base: Encodable) { self.base = base }
        func encode(to encoder: Encoder) throws { try base.encode(to: encoder) }
    }

    private func makeStack(
        cidString: String,
        mlsEnabled: Bool
    ) throws -> (
        cid: ChannelId,
        database: DatabaseContainer,
        events: EventNotificationCenter,
        api: OfflineSwitchAPIClient,
        mlsClient: MlsClient,
        e2e: E2eRepository,
        repository: MessageRepository,
        peerProvider: Provider?,
        peerGroup: Group?,
        cleanup: () -> Void
    ) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ios016-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "ios016-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deviceStore = MlsDeviceIdStore(defaults: defaults, legacyDefaults: defaults, secureStore: SecureStore())
        let mlsClient = MlsClient(storageFolderURL: root, deviceIdStore: deviceStore, userDefaults: defaults, importLegacyStorage: false)
        try mlsClient.setup(with: "sender-a")

        let cid = try ChannelId(cid: cidString)
        var peerProvider: Provider?
        var peerGroup: Group?
        if mlsEnabled {
            let native = try XCTUnwrap(mlsClient.provider)
            let signer = try XCTUnwrap(mlsClient.identity)
            let group = try Group.createWithCid(provider: native, founder: signer, cid: cid.rawValue)
            let pp = Provider()
            let peer = try Identity(provider: pp, userId: "peer-b")
            let join = try group.addMembers(provider: native, sender: signer, newMembers: [peer.keyPackage(provider: pp)])
            try group.mergePendingCommit(provider: native)
            try group.saveState(provider: native)
            peerGroup = try Group.joinWithWelcome(provider: pp, welcome: XCTUnwrap(join.welcome), ratchetTree: group.exportRatchetTree())
            peerProvider = pp
        }

        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !database.persistentStoreCoordinator.persistentStores.isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)

        let now = Date()
        let account = CurrentUserPayload(
            id: "sender-a", projectId: "project", name: "Sender A", imageURL: nil,
            phone: nil, email: nil, role: .user, createdAt: now, updatedAt: now, deactivatedAt: nil,
            lastActiveAt: now, isOnline: true, isInvisible: false, isBanned: false, isBlocked: false,
            language: nil, isEmailVerified: true, bellBoyId: "", aboutMe: ""
        )
        let channelJSON: [String: Any] = [
            "channel": [
                "cid": cid.rawValue,
                "type": cid.type.rawValue,
                "mls_enabled": mlsEnabled,
                "created_at": "2026-12-05T07:00:00Z",
                "updated_at": "2026-12-05T07:00:00Z",
                "member_count": 2
            ],
            "messages": [],
            "read": []
        ]
        try database.writeAndWait { session in
            try session.saveCurrentUser(payload: account, projectId: "project")
            let payload = try JSONDecoder.ermis.decode(
                ChannelPayload.self,
                from: JSONSerialization.data(withJSONObject: channelJSON)
            )
            _ = try session.saveChannel(payload: payload)
        }

        let url = try XCTUnwrap(URL(string: "https://ios016.invalid"))
        let encoder = DefaultRequestEncoder(baseURL: url, authURL: url, stickerURL: url, apiKey: APIKey("fixture"))
        let decoder = DefaultRequestDecoder()
        let config = URLSessionConfiguration.ephemeral
        let api = OfflineSwitchAPIClient(
            sessionConfiguration: config,
            requestEncoder: encoder,
            requestDecoder: decoder,
            uploader: ErmisUploader(uploadClient: ErmisUploadClient(encoder: encoder, decoder: decoder, sessionConfiguration: config)),
            downloader: ErmisDownloader(client: ErmisDownloadClient(sessionConfiguration: config))
        )
        api.deviceId = try XCTUnwrap(mlsClient.currentDeviceId)
        api.cidString = cid.rawValue
        let events = EventNotificationCenter(database: database)
        let e2e = E2eRepository(database: database, eventNotificationCenter: events, mlsClient: mlsClient, apiClient: api)
        let repository = MessageRepository(database: database, apiClient: api, e2eRepository: e2e)

        return (cid, database, events, api, mlsClient, e2e, repository, peerProvider, peerGroup, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        })
    }

    private func enqueuePendingMessage(
        in database: DatabaseContainer,
        cid: ChannelId,
        id: String,
        text: String,
        createdAt: Date
    ) throws {
        try database.writeAndWait { session in
            let dto = try session.createNewMessage(
                in: cid,
                messageId: id,
                text: text,
                quotedMessageId: nil
            )
            dto.createdAt = createdAt.bridgeDate
            dto.updatedAt = createdAt.bridgeDate
            dto.locallyCreatedAt = createdAt.bridgeDate
            dto.localMessageState = .pendingSend
        }
    }

    func testE2eeOfflineSendsAutoDeliverViaPostMessageOnReconnectWithoutReconcileTrap() throws {
        let s = try makeStack(cidString: "team:project:ios016-e2ee", mlsEnabled: true)
        defer { s.cleanup() }

        var networkAvailable = false
        s.repository.isNetworkAvailable = { networkAvailable }
        s.api.isOnline = false

        let sender = MessageSender(
            messageRepository: s.repository,
            eventsNotificationCenter: s.events,
            database: s.database,
            apiClient: s.api
        )
        _ = sender

        let msg1 = UUID().uuidString.lowercased()
        let msg2 = UUID().uuidString.lowercased()
        try enqueuePendingMessage(in: s.database, cid: s.cid, id: msg1, text: "offline-e2ee-1", createdAt: Date())
        try enqueuePendingMessage(in: s.database, cid: s.cid, id: msg2, text: "offline-e2ee-2", createdAt: Date().addingTimeInterval(1))

        let bothKeptInSending = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            var ok = false
            s.database.backgroundReadOnlyContext.performAndWait {
                let m1 = s.database.backgroundReadOnlyContext.message(id: msg1)
                let m2 = s.database.backgroundReadOnlyContext.message(id: msg2)
                ok = m1?.localMessageState == .sending && m2?.localMessageState == .sending
            }
            return ok
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [bothKeptInSending], timeout: 5), .completed)

        // Verify both sealed intents stayed `.sealed` (requiresReconcile == false) while offline.
        for id in [msg1, msg2] {
            let intent = try XCTUnwrap(s.e2e.outgoingSendIntent(uuid: id))
            XCTAssertEqual(intent.phase, .sealed)
            XCTAssertFalse(intent.requiresReconcile)
        }

        // Simulate coming back online & WebSocket connected event.
        networkAvailable = true
        s.api.isOnline = true
        s.events.process(ConnectionStatusUpdated(webSocketConnectionState: .connected(connectionId: "conn-1")))

        let bothDelivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            var ok = false
            s.database.backgroundReadOnlyContext.performAndWait {
                let m1 = s.database.backgroundReadOnlyContext.message(id: msg1)
                let m2 = s.database.backgroundReadOnlyContext.message(id: msg2)
                ok = m1?.localMessageState == nil && m2?.localMessageState == nil
            }
            return ok
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [bothDelivered], timeout: 5), .completed)

        // Must have used POST /message, never /message/reconcile.
        XCTAssertFalse(s.api.paths.contains(where: { $0.hasSuffix("/message/reconcile") }))
        XCTAssertEqual(Set(s.api.acceptedMessages.keys), Set([msg1, msg2]))

        // Peer must decrypt both offline messages cleanly.
        let peerGroup = try XCTUnwrap(s.peerGroup)
        let peerProvider = try XCTUnwrap(s.peerProvider)
        for (id, expectedText) in [(msg1, "offline-e2ee-1"), (msg2, "offline-e2ee-2")] {
            let msg = try XCTUnwrap(s.api.acceptedMessages[id])
            let b64 = try XCTUnwrap(msg["mls_ciphertext"] as? String)
            let cipher = try XCTUnwrap(Data(base64Encoded: b64))
            let processed = try peerGroup.processMessageDeferred(provider: peerProvider, msg: cipher)
            let payload = try JSONDecoder().decode(E2ePayload.self, from: XCTUnwrap(processed.content))
            XCTAssertEqual(payload.text, expectedText)
        }
    }

    func testE2eeOfflineTransportRaceRevertsIntentToSealedAndSucceedsAfterRelaunch() throws {
        let s = try makeStack(cidString: "team:project:ios016-race", mlsEnabled: true)
        defer { s.cleanup() }

        // Network probe transiently reports true, but transport fails locally with -1009.
        s.repository.isNetworkAvailable = { true }
        s.api.isOnline = false

        let msgId = UUID().uuidString.lowercased()
        try enqueuePendingMessage(in: s.database, cid: s.cid, id: msgId, text: "offline-race-msg", createdAt: Date())

        let firstAttempt = expectation(description: "first send fails with -1009")
        s.repository.sendMessage(with: msgId) { result in
            XCTAssertNotNil(result.error)
            firstAttempt.fulfill()
        }
        wait(for: [firstAttempt], timeout: 5)

        // Intent must have reverted to `.sealed` (requiresReconcile == false) and row stays `.sending`.
        let reverted = try XCTUnwrap(s.e2e.outgoingSendIntent(uuid: msgId))
        XCTAssertEqual(reverted.phase, .sealed)
        XCTAssertFalse(reverted.requiresReconcile)

        // Simulate app kill & reopen while online: rescueMessagesStuckInSending requeues to `.pendingSend`.
        try s.database.writeAndWait { session in
            session.rescueMessagesStuckInSending()
            XCTAssertEqual(session.message(id: msgId)?.localMessageState, .pendingSend)
        }

        s.api.isOnline = true
        let secondAttempt = expectation(description: "post-relaunch send succeeds via POST /message")
        s.repository.sendMessage(with: msgId) { result in
            XCTAssertNil(result.error)
            secondAttempt.fulfill()
        }
        wait(for: [secondAttempt], timeout: 5)

        XCTAssertFalse(s.api.paths.contains(where: { $0.hasSuffix("/message/reconcile") }))
        XCTAssertNotNil(s.api.acceptedMessages[msgId])
    }

    func testNonE2eeDmOfflineMessageSurvivesRelaunchAndDeliversWithoutDisappearing() throws {
        let s = try makeStack(cidString: "messaging:project:ios016-dm", mlsEnabled: false)
        defer { s.cleanup() }

        var networkAvailable = false
        s.repository.isNetworkAvailable = { networkAvailable }
        s.api.isOnline = false

        let msgId = UUID().uuidString.lowercased()
        try enqueuePendingMessage(in: s.database, cid: s.cid, id: msgId, text: "offline-dm-hello", createdAt: Date())

        let offlineAttempt = expectation(description: "offline DM send kept in sending")
        s.repository.sendMessage(with: msgId) { result in
            XCTAssertNotNil(result.error)
            offlineAttempt.fulfill()
        }
        wait(for: [offlineAttempt], timeout: 5)

        // Simulate app kill & reopen: previously DM message was DELETED here because encryptedData == nil!
        try s.database.writeAndWait { session in
            XCTAssertEqual(session.message(id: msgId)?.localMessageState, .sending)
            XCTAssertNil(session.message(id: msgId)?.encryptedData)
            session.rescueMessagesStuckInSending()
            let rescued = try XCTUnwrap(session.message(id: msgId), "DM message must not disappear on relaunch")
            XCTAssertEqual(rescued.localMessageState, .pendingSend)
            XCTAssertEqual(rescued.text, "offline-dm-hello")
        }

        // Online again -> delivers with exact message ID.
        networkAvailable = true
        s.api.isOnline = true
        let onlineAttempt = expectation(description: "DM send succeeds online")
        s.repository.sendMessage(with: msgId) { result in
            XCTAssertNil(result.error)
            onlineAttempt.fulfill()
        }
        wait(for: [onlineAttempt], timeout: 5)

        XCTAssertEqual(s.api.acceptedMessages[msgId]?["text"] as? String, "offline-dm-hello")
        s.database.backgroundReadOnlyContext.performAndWait {
            let finalMsg = s.database.backgroundReadOnlyContext.message(id: msgId)
            XCTAssertNotNil(finalMsg)
            XCTAssertNil(finalMsg?.localMessageState)
        }
    }

    func testE2eePerChannelFifoBarrierHoldsNewerSealedBehindDispatchedPredecessor() throws {
        let s = try makeStack(cidString: "team:project:ios017-fifo", mlsEnabled: true)
        defer { s.cleanup() }

        s.repository.isNetworkAvailable = { true }
        s.api.isOnline = true

        // Seed msg1 as an earlier `.dispatched` (unknown-outcome) intent for the same cid.
        let msg1 = UUID().uuidString.lowercased()
        let msg2 = UUID().uuidString.lowercased()
        try enqueuePendingMessage(in: s.database, cid: s.cid, id: msg1, text: "weak-predecessor-1", createdAt: Date())
        try enqueuePendingMessage(in: s.database, cid: s.cid, id: msg2, text: "offline-successor-2", createdAt: Date().addingTimeInterval(1))

        let req1 = MessageRequestBody(id: msg1, user: UserRequestBody(id: "user-1", name: nil, imageURL: nil), text: "weak-predecessor-1")
        let prepared1 = try s.e2e.prepareOutgoingSend(req1, payload: E2ePayload(text: "weak-predecessor-1", attachments: [], stickerUrl: nil), cid: s.cid)
        let dispatched1 = try s.e2e.markOutgoingDispatch(prepared1)
        XCTAssertTrue(dispatched1.requiresReconcile)
        XCTAssertTrue(try s.e2e.hasBlockingDispatchedOutgoingIntent(cid: s.cid, excludingUuid: msg2))
        XCTAssertFalse(try s.e2e.hasBlockingDispatchedOutgoingIntent(cid: s.cid, excludingUuid: msg1))

        // Attempting to send newer `.sealed` msg2 while msg1 is `.dispatched` must hold msg2
        // behind the FIFO barrier (never calling POST /message for msg2 and keeping it `.sealed`).
        let blockedAttempt = expectation(description: "msg2 held behind FIFO barrier")
        s.repository.sendMessage(with: msg2) { result in
            XCTAssertNotNil(result.error)
            blockedAttempt.fulfill()
        }
        wait(for: [blockedAttempt], timeout: 5)

        XCTAssertNil(s.api.acceptedMessages[msg2], "Newer msg2 must not jump ahead of unknown-outcome msg1")
        let intent2 = try XCTUnwrap(s.e2e.outgoingSendIntent(uuid: msg2))
        XCTAssertEqual(intent2.phase, .sealed)
        XCTAssertFalse(intent2.requiresReconcile)

        // Once predecessor msg1 settles (accepted), barrier clears and msg2 delivers via POST /message.
        try s.e2e.acceptOutgoingSend(dispatched1)
        XCTAssertFalse(try s.e2e.hasBlockingDispatchedOutgoingIntent(cid: s.cid, excludingUuid: msg2))

        try s.database.writeAndWait { session in
            session.rescueMessagesStuckInSending()
        }
        let delivered2 = expectation(description: "msg2 delivers after msg1 settles")
        s.repository.sendMessage(with: msg2) { result in
            XCTAssertNil(result.error)
            delivered2.fulfill()
        }
        wait(for: [delivered2], timeout: 5)
        XCTAssertNotNil(s.api.acceptedMessages[msg2])
    }
}
