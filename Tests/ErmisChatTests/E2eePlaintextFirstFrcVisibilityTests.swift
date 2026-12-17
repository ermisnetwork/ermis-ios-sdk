//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import XCTest
@testable import ErmisChat

final class E2eePlaintextFirstFrcVisibilityTests: XCTestCase {
    private let cidRaw = "team:project:e2ee-plaintext-first"

    private final class FRCChangeRecorder: NSObject, NSFetchedResultsControllerDelegate {
        struct Event: Equatable {
            let id: String
            let type: NSFetchedResultsChangeType
        }

        private(set) var events: [Event] = []

        func reset() {
            events.removeAll()
        }

        func controller(
            _ controller: NSFetchedResultsController<NSFetchRequestResult>,
            didChange anObject: Any,
            at indexPath: IndexPath?,
            for type: NSFetchedResultsChangeType,
            newIndexPath: IndexPath?
        ) {
            guard let message = anObject as? MessageDTO else { return }
            events.append(Event(id: message.id, type: type))
        }
    }

    private func makeDatabase(kind: DatabaseContainer.Kind = .inMemory) throws -> DatabaseContainer {
        DatabaseContainer.cachedModel = nil
        let database = DatabaseContainer(
            kind: kind,
            shouldResetEphemeralValuesOnStart: false
        )
        let storeLoaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                !database.persistentStoreCoordinator.persistentStores.isEmpty
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [storeLoaded], timeout: 5), .completed)
        return database
    }

    private func close(_ database: DatabaseContainer) {
        for context in database.allContext {
            context.performAndWait { context.reset() }
        }
        for store in database.persistentStoreCoordinator.persistentStores {
            try? database.persistentStoreCoordinator.remove(store)
        }
    }

    private func pumpViewContextMerge(
        in database: DatabaseContainer,
        timeout: TimeInterval = 0.25
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        database.viewContext.performAndWait {
            database.viewContext.processPendingChanges()
        }
    }

    private func messageJSON(
        id: String,
        text: String = "",
        createdAt: String,
        type: String = "regular",
        encryptedBytes: [UInt8]? = nil,
        deletedAt: String? = nil,
        parentId: String? = nil
    ) -> String {
        var fields: [String] = [
            "\"id\":\"\(id)\"",
            "\"cid\":\"\(cidRaw)\"",
            "\"type\":\"\(type)\"",
            "\"user\":{\"id\":\"sender\",\"project_id\":\"project\"}",
            "\"text\":\"\(text)\"",
            "\"created_at\":\"\(createdAt)\"",
            "\"updated_at\":\"\(createdAt)\""
        ]
        if let encryptedBytes {
            let bytesString = encryptedBytes.map(String.init).joined(separator: ",")
            fields.append("\"mls_ciphertext\":[\(bytesString)]")
            fields.append("\"mls_epoch\":3")
            fields.append("\"group_generation\":1")
        }
        if let deletedAt {
            fields.append("\"deleted_at\":\"\(deletedAt)\"")
        }
        if let parentId {
            fields.append("\"parent_id\":\"\(parentId)\"")
        }
        return "{\(fields.joined(separator: ","))}"
    }

    private func channelPayload(messages: [String], lastMessageAt: String) throws -> ChannelPayload {
        let json = """
        {
          "channel": {
            "cid": "\(cidRaw)",
            "type": "team",
            "save_message": true,
            "last_message_at": "\(lastMessageAt)",
            "created_at": "2026-12-15T01:00:00.000Z",
            "updated_at": "\(lastMessageAt)",
            "member_count": 2,
            "mls_enabled": true
          },
          "messages": [\(messages.joined(separator: ","))],
          "read": []
        }
        """
        return try JSONDecoder.default.decode(ChannelPayload.self, from: Data(json.utf8))
    }

    private func eventPayload(type: String, messageJSON: String, createdAt: String) throws -> EventPayload {
        let json = """
        {
          "type": "\(type)",
          "cid": "\(cidRaw)",
          "created_at": "\(createdAt)",
          "message": \(messageJSON)
        }
        """
        return try JSONDecoder.default.decode(EventPayload.self, from: Data(json.utf8))
    }

    // MARK: - 1. Core Data v9 -> v10 Lightweight Migration

    func testCoreDataModelV9ToV10LightweightMigrationDefaultsTerminalStateAndPreservesRows() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coredata-v9-v10-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("ermis-v9.sqlite")
        let modelDir = try XCTUnwrap(Bundle.ermisChat.url(forResource: "ErmisChatModel", withExtension: "momd"))
        let modelV9 = try XCTUnwrap(
            NSManagedObjectModel(contentsOf: modelDir.appendingPathComponent("ErmisChatModel 9.mom"))
        )
        XCTAssertNil(
            modelV9.entitiesByName["MessageDTO"]?.attributesByName["e2eeTerminalStateRaw"],
            "Model v9 must not contain e2eeTerminalStateRaw prior to lightweight migration"
        )

        let v9Coordinator = NSPersistentStoreCoordinator(managedObjectModel: modelV9)
        let v9Store = try v9Coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: storeURL,
            options: nil
        )
        let v9Context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        v9Context.persistentStoreCoordinator = v9Coordinator

        let cipherPending = Data([10, 20, 30, 40])
        let cipherDecrypted = Data([50, 60, 70, 80])
        let cipherDecryptedHash = Data(SHA256.hash(data: cipherDecrypted))

        try v9Context.performAndWait {
            let now = Date(timeIntervalSince1970: 1_700_000_000)

            let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: v9Context)
            user.setValue("sender-v9", forKey: "id")
            user.setValue("project", forKey: "projectId")
            user.setValue(false, forKey: "isOnline")
            user.setValue([String](), forKey: "teams")

            let channel = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: v9Context)
            channel.setValue(cidRaw, forKey: "cid")
            channel.setValue("team", forKey: "typeRawValue")
            channel.setValue(now, forKey: "createdAt")
            channel.setValue(now, forKey: "updatedAt")
            channel.setValue(now, forKey: "defaultSortingAt")
            channel.setValue(true, forKey: "mlsEnabled")

            let msgPending = NSEntityDescription.insertNewObject(forEntityName: "MessageDTO", into: v9Context)
            msgPending.setValue("msg-v9-pending", forKey: "id")
            msgPending.setValue(cidRaw, forKey: "cid")
            msgPending.setValue("", forKey: "text")
            msgPending.setValue(cipherPending, forKey: "encryptedData")
            msgPending.setValue("regular", forKey: "type")
            msgPending.setValue(now, forKey: "createdAt")
            msgPending.setValue(now, forKey: "updatedAt")
            msgPending.setValue(now, forKey: "defaultSortingKey")
            msgPending.setValue(false, forKey: "isSilent")
            msgPending.setValue(false, forKey: "mentionedAll")
            msgPending.setValue([String](), forKey: "latestReactions")
            msgPending.setValue([String](), forKey: "ownReactions")
            msgPending.setValue([String: Int](), forKey: "reactionCounts")
            msgPending.setValue([String: Int](), forKey: "reactionScores")
            msgPending.setValue(user, forKey: "user")
            msgPending.setValue(channel, forKey: "channel")

            let msgDecrypted = NSEntityDescription.insertNewObject(forEntityName: "MessageDTO", into: v9Context)
            msgDecrypted.setValue("msg-v9-decrypted", forKey: "id")
            msgDecrypted.setValue(cidRaw, forKey: "cid")
            msgDecrypted.setValue("hello from v9", forKey: "text")
            msgDecrypted.setValue(cipherDecrypted, forKey: "encryptedData")
            msgDecrypted.setValue("regular", forKey: "type")
            msgDecrypted.setValue(now.addingTimeInterval(10), forKey: "createdAt")
            msgDecrypted.setValue(now.addingTimeInterval(10), forKey: "updatedAt")
            msgDecrypted.setValue(now.addingTimeInterval(10), forKey: "defaultSortingKey")
            msgDecrypted.setValue(false, forKey: "isSilent")
            msgDecrypted.setValue(false, forKey: "mentionedAll")
            msgDecrypted.setValue([String](), forKey: "latestReactions")
            msgDecrypted.setValue([String](), forKey: "ownReactions")
            msgDecrypted.setValue([String: Int](), forKey: "reactionCounts")
            msgDecrypted.setValue([String: Int](), forKey: "reactionScores")
            msgDecrypted.setValue(user, forKey: "user")
            msgDecrypted.setValue(channel, forKey: "channel")

            let decrypt = NSEntityDescription.insertNewObject(forEntityName: "MessageDecryptDTO", into: v9Context)
            decrypt.setValue("msg-v9-decrypted", forKey: "messageId")
            decrypt.setValue("hello from v9", forKey: "text")
            decrypt.setValue(cipherDecryptedHash, forKey: "ciphertextHash")
            decrypt.setValue(msgDecrypted, forKey: "message")

            try v9Context.save()
            v9Context.reset()
        }
        try v9Coordinator.remove(v9Store)

        // Open existing v9 SQLite store with current Model v10 via DatabaseContainer.
        let migratedDB = try makeDatabase(kind: .onDisk(databaseFileURL: storeURL))
        let openedURL = migratedDB.persistentStoreCoordinator.persistentStores.first?.url
        XCTAssertEqual(openedURL?.standardizedFileURL, storeURL.standardizedFileURL)
        XCTAssertNotNil(
            migratedDB.managedObjectModel.entitiesByName["MessageDTO"]?.attributesByName["e2eeTerminalStateRaw"],
            "Current model must be v10 with e2eeTerminalStateRaw"
        )

        try migratedDB.writeAndWait { session in
            let pending = try XCTUnwrap(session.message(id: "msg-v9-pending"))
            XCTAssertEqual(pending.e2eeTerminalStateRaw, 0)
            XCTAssertEqual(pending.e2eeTerminalState, .normal)
            XCTAssertEqual(pending.encryptedData, cipherPending)

            let decrypted = try XCTUnwrap(session.message(id: "msg-v9-decrypted"))
            XCTAssertEqual(decrypted.e2eeTerminalStateRaw, 0)
            XCTAssertEqual(decrypted.text, "hello from v9")
            XCTAssertEqual(decrypted.decryptedMessage?.text, "hello from v9")

            // Persist Option A terminal state on v10 store and verify survival across cold reopen.
            pending.e2eeTerminalState = .terminalUnavailable
        }
        close(migratedDB)

        let reopenedDB = try makeDatabase(kind: .onDisk(databaseFileURL: storeURL))
        defer { close(reopenedDB) }

        try reopenedDB.viewContext.performAndWait {
            let pending = try XCTUnwrap(MessageDTO.load(id: "msg-v9-pending", context: reopenedDB.viewContext))
            XCTAssertEqual(pending.e2eeTerminalStateRaw, 1)
            let model = try pending.asModel()
            XCTAssertTrue(model.isEncrypted)
            XCTAssertEqual(
                model.encryptedMessageState,
                .unavailable,
                "Option A terminal unavailable must survive cold restart with an empty in-memory EncryptedMessageStateStore"
            )
        }
    }

    // MARK: - 2. FRC Visibility Gate (Option A Zero-Skeleton + Single Insert + Terminal Unavailable)

    func testFrcHidesPendingE2eeShowsPlaintextInSingleInsertAndShowsOptionATerminalUnavailableAfterColdRestart() throws {
        let database = try makeDatabase()
        defer { close(database) }

        let channelId = try ChannelId(cid: cidRaw)
        let cipherPendingA: [UInt8] = [1, 2, 3, 4]
        let cipherPendingB: [UInt8] = [5, 6, 7, 8]
        let cipherDeleted: [UInt8] = [9, 10, 11, 12]
        let cipherReply: [UInt8] = [13, 14, 15, 16]

        try database.writeAndWait { session in
            let payload = try channelPayload(
                messages: [
                    messageJSON(id: "m-plain", text: "plain hello", createdAt: "2026-12-15T02:00:00.000Z"),
                    messageJSON(id: "m-system", text: "channel encrypted", createdAt: "2026-12-15T02:01:00.000Z", type: "system"),
                    messageJSON(
                        id: "m-deleted",
                        text: "",
                        createdAt: "2026-12-15T02:02:00.000Z",
                        type: "deleted",
                        encryptedBytes: cipherDeleted,
                        deletedAt: "2026-12-15T02:02:05.000Z"
                    ),
                    messageJSON(
                        id: "m-pending-terminal",
                        text: "",
                        createdAt: "2026-12-15T02:03:00.000Z",
                        encryptedBytes: cipherPendingA
                    )
                ],
                lastMessageAt: "2026-12-15T02:03:00.000Z"
            )
            _ = try session.saveChannel(payload: payload)

            // Also seed a local pending-send E2EE row (must stay visible immediately).
            let localMsg = MessageDTO.loadOrCreate(id: "m-local-send", context: session as! NSManagedObjectContext, cache: nil)
            let channel = try XCTUnwrap(session.channel(cid: channelId))
            let author = try XCTUnwrap(session.message(id: "m-plain")?.user)
            localMsg.cid = cidRaw
            localMsg.channel = channel
            localMsg.user = author
            localMsg.text = "sending now"
            localMsg.encryptedData = Data([99, 98, 97])
            localMsg.type = MessageType.regular.rawValue
            localMsg.createdAt = ISO8601DateFormatter().date(from: "2026-12-15T02:04:00Z")!.bridgeDate
            localMsg.updatedAt = localMsg.createdAt
            localMsg.locallyCreatedAt = localMsg.createdAt
            localMsg.localMessageState = .pendingSend
            localMsg.isSilent = false
            localMsg.mentionedAll = false
            localMsg.reactionCounts = [:]
            localMsg.reactionScores = [:]
        }

        let request = MessageDTO.messagesFetchRequest(
            for: channelId,
            pageSize: 50,
            sortAscending: true,
            deletedMessagesVisibility: .alwaysVisible,
            shouldShowShadowedMessages: false
        )
        let frc = NSFetchedResultsController(
            fetchRequest: request,
            managedObjectContext: database.viewContext,
            sectionNameKeyPath: nil,
            cacheName: nil
        )
        let recorder = FRCChangeRecorder()
        frc.delegate = recorder
        try frc.performFetch()

        let initialIds = (frc.fetchedObjects ?? []).map(\.id)
        XCTAssertEqual(initialIds, ["m-plain", "m-system", "m-deleted", "m-local-send"])
        XCTAssertFalse(initialIds.contains("m-pending-terminal"), "Pending E2EE ciphertext must be hidden by FRC")

        // Insert a second pending E2EE message via realtime event -> 0 FRC insert events!
        recorder.reset()
        try database.writeAndWait { session in
            let event = try eventPayload(
                type: "message.new",
                messageJSON: messageJSON(
                    id: "m-pending-decrypt",
                    text: "",
                    createdAt: "2026-12-15T02:05:00.000Z",
                    encryptedBytes: cipherPendingB
                ),
                createdAt: "2026-12-15T02:05:00.000Z"
            )
            try session.saveEvent(payload: event)
        }
        pumpViewContextMerge(in: database)
        XCTAssertTrue(
            recorder.events.filter { $0.id == "m-pending-decrypt" }.isEmpty,
            "Inserting a pending undecrypted E2EE row must NOT emit any FRC skeleton insert"
        )
        XCTAssertFalse((frc.fetchedObjects ?? []).map(\.id).contains("m-pending-decrypt"))

        // Commit decrypted plaintext -> FRC emits a SINGLE `.insert` with plaintext!
        recorder.reset()
        let hashB = Data(SHA256.hash(data: Data(cipherPendingB)))
        try database.writeAndWait { session in
            try session.saveMessageDecrypt(
                payload: E2ePayload(text: "decrypted plaintext!", attachments: [], stickerUrl: nil),
                messageId: "m-pending-decrypt",
                ciphertextHash: hashB
            )
        }
        pumpViewContextMerge(in: database)
        let decryptEvents = recorder.events.filter { $0.id == "m-pending-decrypt" }
        XCTAssertEqual(decryptEvents.map(\.type), [.insert], "Decrypt commit must produce a single FRC .insert")
        let decryptedDTO = try XCTUnwrap((frc.fetchedObjects ?? []).first(where: { $0.id == "m-pending-decrypt" }))
        let decryptedModel = try decryptedDTO.asModel()
        XCTAssertEqual(decryptedModel.text, "decrypted plaintext!")
        XCTAssertFalse(decryptedModel.isEncrypted)
        XCTAssertNil(decryptedModel.encryptedMessageState)

        // Mark `m-pending-terminal` as Option A terminal unavailable -> FRC emits a single `.insert`
        // and ChatMessage reports `.unavailable` even with empty in-memory EncryptedMessageStateStore!
        recorder.reset()
        try database.writeAndWait { session in
            let dto = try XCTUnwrap(session.message(id: "m-pending-terminal"))
            dto.e2eeTerminalState = .terminalUnavailable
        }
        pumpViewContextMerge(in: database)
        let terminalEvents = recorder.events.filter { $0.id == "m-pending-terminal" }
        XCTAssertEqual(terminalEvents.map(\.type), [.insert], "Option A terminal state must trigger single FRC .insert")
        let terminalDTO = try XCTUnwrap((frc.fetchedObjects ?? []).first(where: { $0.id == "m-pending-terminal" }))
        let terminalModel = try terminalDTO.asModel()
        XCTAssertTrue(terminalModel.isEncrypted)
        XCTAssertEqual(terminalModel.encryptedMessageState, .unavailable)

        // Thread replies predicate also hides pending E2EE replies and reveals them on decrypt.
        try database.writeAndWait { session in
            let event = try eventPayload(
                type: "message.new",
                messageJSON: messageJSON(
                    id: "m-reply-pending",
                    text: "",
                    createdAt: "2026-12-15T02:06:00.000Z",
                    type: "reply",
                    encryptedBytes: cipherReply,
                    parentId: "m-plain"
                ),
                createdAt: "2026-12-15T02:06:00.000Z"
            )
            try session.saveEvent(payload: event)
        }
        pumpViewContextMerge(in: database)
        try database.viewContext.performAndWait {
            XCTAssertNotNil(
                MessageDTO.load(id: "m-reply-pending", context: database.viewContext),
                "Pending E2EE reply must exist in Core Data while hidden by threadRepliesPredicate"
            )
            let replyRequest = MessageDTO.repliesFetchRequest(
                for: "m-plain",
                pageSize: 20,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false
            )
            XCTAssertTrue(try database.viewContext.fetch(replyRequest).isEmpty)
        }
        try database.writeAndWait { session in
            try session.saveMessageDecrypt(
                payload: E2ePayload(text: "decrypted reply", attachments: [], stickerUrl: nil),
                messageId: "m-reply-pending",
                ciphertextHash: Data(SHA256.hash(data: Data(cipherReply)))
            )
        }
        pumpViewContextMerge(in: database)
        try database.viewContext.performAndWait {
            let replyRequest = MessageDTO.repliesFetchRequest(
                for: "m-plain",
                pageSize: 20,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false
            )
            XCTAssertEqual(try database.viewContext.fetch(replyRequest).map(\.id), ["m-reply-pending"])
        }
    }

    // MARK: - 3. Channel Preview Eligibility & Promotion on saveMessageDecrypt

    func testChannelPreviewIgnoresPendingE2eeAndPromotesOnSaveMessageDecrypt() throws {
        let database = try makeDatabase()
        defer { close(database) }

        let channelId = try ChannelId(cid: cidRaw)
        let cipherOld: [UInt8] = [1, 1, 1]
        let cipher1: [UInt8] = [2, 2, 2]
        let cipher2: [UInt8] = [3, 3, 3]
        let cipher3: [UInt8] = [4, 4, 4]

        // Seed channel with one decrypted message as current preview.
        try database.writeAndWait { session in
            let payload = try channelPayload(
                messages: [
                    messageJSON(id: "m1", text: "", createdAt: "2026-12-15T03:00:00.000Z", encryptedBytes: cipher1)
                ],
                lastMessageAt: "2026-12-15T03:00:00.000Z"
            )
            let channel = try session.saveChannel(payload: payload)
            XCTAssertNil(channel.previewMessage, "Pending E2EE message must NOT become channel preview")

            let msg1 = try XCTUnwrap(session.message(id: "m1"))
            XCTAssertFalse(
                MessageDTO.isEligibleChannelPreview(msg1, cid: cidRaw, context: session as! NSManagedObjectContext)
            )

            try session.saveMessageDecrypt(
                payload: E2ePayload(text: "first decrypted", attachments: [], stickerUrl: nil),
                messageId: "m1",
                ciphertextHash: Data(SHA256.hash(data: Data(cipher1)))
            )
            XCTAssertTrue(
                MessageDTO.isEligibleChannelPreview(msg1, cid: cidRaw, context: session as! NSManagedObjectContext)
            )
            XCTAssertEqual(channel.previewMessage?.id, "m1")
            XCTAssertEqual(channel.previewMessage?.text, "first decrypted")
        }

        // Newer pending E2EE message arrives via /query (`saveChannel`) -> preview stays on m1!
        try database.writeAndWait { session in
            let payload = try channelPayload(
                messages: [
                    messageJSON(id: "m1", text: "", createdAt: "2026-12-15T03:00:00.000Z", encryptedBytes: cipher1),
                    messageJSON(id: "m2", text: "", createdAt: "2026-12-15T03:05:00.000Z", encryptedBytes: cipher2)
                ],
                lastMessageAt: "2026-12-15T03:05:00.000Z"
            )
            let channel = try session.saveChannel(payload: payload)
            XCTAssertEqual(channel.previewMessage?.id, "m1", "Pending E2EE row in /query must NOT flash Encrypted message preview")
        }

        // Newer pending E2EE message arrives via realtime `message.new` -> preview still stays on m1!
        try database.writeAndWait { session in
            let event = try eventPayload(
                type: "message.new",
                messageJSON: messageJSON(id: "m3", text: "", createdAt: "2026-12-15T03:10:00.000Z", encryptedBytes: cipher3),
                createdAt: "2026-12-15T03:10:00.000Z"
            )
            try session.saveEvent(payload: event)
            let channel = try XCTUnwrap(session.channel(cid: channelId))
            XCTAssertEqual(channel.previewMessage?.id, "m1", "Realtime pending E2EE message must NOT overwrite preview before decrypt")
        }

        // Decrypt m3 -> immediately promotes channel.previewMessage to m3 in the same transaction!
        try database.writeAndWait { session in
            try session.saveMessageDecrypt(
                payload: E2ePayload(text: "latest decrypted", attachments: [], stickerUrl: nil),
                messageId: "m3",
                ciphertextHash: Data(SHA256.hash(data: Data(cipher3)))
            )
            let channel = try XCTUnwrap(session.channel(cid: channelId))
            XCTAssertEqual(channel.previewMessage?.id, "m3")
            XCTAssertEqual(channel.previewMessage?.text, "latest decrypted")
        }

        // Decrypting an older historical message must NOT demote the newer preview m3.
        try database.writeAndWait { session in
            let oldPayload = try channelPayload(
                messages: [
                    messageJSON(id: "m0", text: "", createdAt: "2026-12-15T02:50:00.000Z", encryptedBytes: cipherOld)
                ],
                lastMessageAt: "2026-12-15T03:10:00.000Z"
            )
            _ = try session.saveChannel(payload: oldPayload)
            try session.saveMessageDecrypt(
                payload: E2ePayload(text: "older historical", attachments: [], stickerUrl: nil),
                messageId: "m0",
                ciphertextHash: Data(SHA256.hash(data: Data(cipherOld)))
            )
            let channel = try XCTUnwrap(session.channel(cid: channelId))
            XCTAssertEqual(channel.previewMessage?.id, "m3")
        }
    }

    // MARK: - 4. No-Blank-Timeline Guard on ChannelDTO.saveChannel

    func testNoBlankTimelineGuardPreservesExistingDecryptedMessagesWhenQueryReturnsOnlyPendingE2ee() throws {
        let database = try makeDatabase()
        defer { close(database) }

        let channelId = try ChannelId(cid: cidRaw)

        // Seed 3 decrypted messages m1..m3.
        try database.writeAndWait { session in
            let initial = try channelPayload(
                messages: [
                    messageJSON(id: "m1", text: "", createdAt: "2026-12-15T04:00:00.000Z", encryptedBytes: [11, 1]),
                    messageJSON(id: "m2", text: "", createdAt: "2026-12-15T04:01:00.000Z", encryptedBytes: [11, 2]),
                    messageJSON(id: "m3", text: "", createdAt: "2026-12-15T04:02:00.000Z", encryptedBytes: [11, 3])
                ],
                lastMessageAt: "2026-12-15T04:02:00.000Z"
            )
            _ = try session.saveChannel(payload: initial)
            for (idx, id) in ["m1", "m2", "m3"].enumerated() {
                let cipher = Data([11, UInt8(idx + 1)])
                try session.saveMessageDecrypt(
                    payload: E2ePayload(text: "cached-\(id)", attachments: [], stickerUrl: nil),
                    messageId: id,
                    ciphertextHash: Data(SHA256.hash(data: cipher))
                )
            }
        }

        // Disjoint newer /query page arrives with 3 pending undecrypted E2EE ciphertexts m41..m43.
        try database.writeAndWait { session in
            let disjointPending = try channelPayload(
                messages: [
                    messageJSON(id: "m41", text: "", createdAt: "2026-12-15T05:00:00.000Z", encryptedBytes: [22, 1]),
                    messageJSON(id: "m42", text: "", createdAt: "2026-12-15T05:01:00.000Z", encryptedBytes: [22, 2]),
                    messageJSON(id: "m43", text: "", createdAt: "2026-12-15T05:02:00.000Z", encryptedBytes: [22, 3])
                ],
                lastMessageAt: "2026-12-15T05:02:00.000Z"
            )
            let channel = try session.saveChannel(payload: disjointPending)
            let allIds = Set(channel.messages.map(\.id))
            XCTAssertTrue(
                Set(["m1", "m2", "m3"]).isSubset(of: allIds),
                "No-Blank-Timeline Guard must preserve existing decrypted rows when /query returns only pending E2EE rows"
            )
            XCTAssertTrue(
                Set(["m41", "m42", "m43"]).isSubset(of: allIds),
                "Incoming pending rows must still be persisted so scope_sync can attach decrypts"
            )
        }

        // Verify FRC timeline is NOT blank and still displays m1..m3 cleanly!
        try database.viewContext.performAndWait {
            let request = MessageDTO.messagesFetchRequest(
                for: channelId,
                pageSize: 50,
                sortAscending: true,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false
            )
            let visible = try database.viewContext.fetch(request)
            XCTAssertEqual(visible.map(\.id), ["m1", "m2", "m3"])
        }
    }

    // MARK: - 5. Bulk Core Data Prefetch Batch Persistence Parity

    func testBulkPrefetchSaveMessageDecryptParityAndSinglePreviewPromotion() throws {
        let database = try makeDatabase()
        defer { close(database) }

        let channelId = try ChannelId(cid: cidRaw)
        let persistedCount = 25
        let orphanCount = 5

        let persistedMessages: [(id: String, cipher: Data, text: String)] = (1...persistedCount).map { idx in
            let second = String(format: "%02d", idx)
            return (
                id: "batch-msg-\(second)",
                cipher: Data([UInt8(idx), 0xAA, 0xBB]),
                text: "plaintext-\(idx)"
            )
        }
        let orphanMessages: [(id: String, cipher: Data, text: String)] = (1...orphanCount).map { idx in
            (
                id: "batch-orphan-\(idx)",
                cipher: Data([UInt8(100 + idx), 0xCC, 0xDD]),
                text: "orphan-plaintext-\(idx)"
            )
        }

        try database.writeAndWait { session in
            let jsons = persistedMessages.enumerated().map { idx, item in
                let second = String(format: "%02d", idx + 1)
                return messageJSON(
                    id: item.id,
                    text: "",
                    createdAt: "2026-12-15T06:00:\(second).000Z",
                    encryptedBytes: Array(item.cipher)
                )
            }
            let payload = try channelPayload(messages: jsons, lastMessageAt: "2026-12-15T06:00:25.000Z")
            let channel = try session.saveChannel(payload: payload)
            XCTAssertNil(channel.previewMessage)
            // Mark one row terminal first to verify batch decrypt resets e2eeTerminalStateRaw back to 0.
            session.message(id: "batch-msg-01")?.e2eeTerminalState = .terminalUnavailable
        }

        let allItems = persistedMessages + orphanMessages
        let allIds = Set(allItems.map(\.id))

        try database.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let prefetchedMessages = try MessageDTO.load(ids: allIds, context: context)
            var prefetchedDecrypts = try MessageDecryptDTO.load(messageIds: allIds, context: context)

            XCTAssertEqual(prefetchedMessages.count, persistedCount)
            XCTAssertTrue(prefetchedDecrypts.isEmpty)

            var newestPreviewByChannelCid: [String: MessageDTO] = [:]
            for item in allItems {
                let hash = Data(SHA256.hash(data: item.cipher))
                let saved = try context.saveMessageDecrypt(
                    payload: E2ePayload(text: item.text, attachments: [], stickerUrl: nil),
                    messageId: item.id,
                    ciphertextHash: hash,
                    prefetchedMessages: prefetchedMessages,
                    prefetchedDecrypts: prefetchedDecrypts,
                    promotePreview: false
                )
                prefetchedDecrypts[item.id] = saved

                if let msg = prefetchedMessages[item.id],
                   let channel = msg.channel,
                   MessageDTO.isEligibleChannelPreview(msg, cid: channel.cid, context: context) {
                    let existing = newestPreviewByChannelCid[channel.cid]
                    let candidateDate = (msg.locallyCreatedAt ?? msg.createdAt).bridgeDate
                    let existingDate = existing.map { ($0.locallyCreatedAt ?? $0.createdAt).bridgeDate } ?? .distantPast
                    if candidateDate >= existingDate {
                        newestPreviewByChannelCid[channel.cid] = msg
                    }
                }
            }
            for (_, newest) in newestPreviewByChannelCid {
                context.promoteChannelPreviewIfNewer(newest)
            }
        }

        try database.viewContext.performAndWait {
            let request = MessageDTO.messagesFetchRequest(
                for: channelId,
                pageSize: 50,
                sortAscending: true,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false
            )
            let visible = try database.viewContext.fetch(request)
            XCTAssertEqual(visible.count, persistedCount)
            XCTAssertEqual(visible.first?.e2eeTerminalStateRaw, 0)
            XCTAssertEqual(visible.first?.text, "plaintext-1")
            XCTAssertEqual(visible.last?.text, "plaintext-25")

            let channel = try XCTUnwrap(ChannelDTO.load(cid: channelId, context: database.viewContext))
            XCTAssertEqual(channel.previewMessage?.id, "batch-msg-25")
            XCTAssertEqual(channel.previewMessage?.text, "plaintext-25")

            let savedDecrypts = try MessageDecryptDTO.load(messageIds: allIds, context: database.viewContext)
            XCTAssertEqual(savedDecrypts.count, persistedCount + orphanCount)
            for item in orphanMessages {
                XCTAssertEqual(savedDecrypts[item.id]?.text, item.text)
            }
        }
    }

    // MARK: - 6. Scope Sync Chunking & Priority Ordering

    func testScopeSyncCursorChunkingAndPriorityOrdering() {
        let cursor = ScopeSyncCursorPayload(createdAt: "2026-12-15T00:00:00.000Z", eventId: "00000000-0000-4000-8000-000000000000")
        let cursors45 = Dictionary(
            uniqueKeysWithValues: (0..<45).map { (String(format: "team:project:scope-%02d", $0), cursor) }
        )

        let normalChunks = E2eRepository.chunkScopeSyncCursors(cursors45, priorityCid: nil)
        XCTAssertEqual(normalChunks.map(\.count), [20, 20, 5])
        XCTAssertEqual(
            normalChunks.reduce(into: Set<String>()) { $0.formUnion($1.keys) },
            Set(cursors45.keys)
        )

        let priorityCid = "team:project:scope-37"
        let priorityChunks = E2eRepository.chunkScopeSyncCursors(cursors45, priorityCid: priorityCid)
        XCTAssertEqual(priorityChunks.map(\.count), [1, 20, 20, 4])
        XCTAssertEqual(priorityChunks.first?.keys.map { $0 }, [priorityCid])
        XCTAssertEqual(
            priorityChunks.reduce(into: Set<String>()) { $0.formUnion($1.keys) },
            Set(cursors45.keys)
        )
    }
}
