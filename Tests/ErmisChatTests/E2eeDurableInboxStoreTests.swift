import CoreData
import CryptoKit
import XCTest
@testable import ErmisChat

final class E2eeDurableInboxStoreTests: XCTestCase {
    private let accountId = "account-1"
    private let scopeCid = "team:project:durable-inbox"

    func testEmptyPageCannotAdvanceCursorPastUnmaterializedEvent() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let previous = try envelope()
        let cursor = ScopeSyncCursorPayload(createdAt: previous.createdAtRaw, eventId: previous.eventId)
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [previous], hasMore: false, nextCursor: cursor)
        let unseen = ScopeSyncCursorPayload(createdAt: "2026-08-06T10:00:01.123456Z", eventId: "unseen")
        XCTAssertThrowsError(try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [], hasMore: false, nextCursor: unseen))
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), cursor)
    }

    func testIncompletePageDoesNotAcknowledgeUnreturnedTailAndRetryRetainsBothEvents() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let first = try envelope()
        let tail = try envelope(eventId: "22222222-2222-4222-8222-222222222222", createdAt: "2026-08-06T10:00:01.123456Z")
        let cursor = ScopeSyncCursorPayload(createdAt: tail.createdAtRaw, eventId: tail.eventId)
        XCTAssertThrowsError(try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [first], hasMore: false, nextCursor: cursor))
        XCTAssertNil(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid))
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [first, tail], hasMore: false, nextCursor: cursor)
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), cursor)
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).count, 2)
    }

    private func makeDatabase() throws -> DatabaseContainer {
        try makeDatabase(kind: .inMemory)
    }

    private func makeDatabase(kind: DatabaseContainer.Kind) throws -> DatabaseContainer {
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

    private func envelope(
        eventId: String = "11111111-1111-4111-8111-111111111111",
        value: Int = 1,
        createdAt: String = "2026-08-06T10:00:00.123456Z"
    ) throws -> E2eSyncEventEnvelope {
        let json = """
        {
          "event_id": "\(eventId)",
          "created_at": "\(createdAt)",
          "type": "future_event",
          "data": {"value": \(value)}
        }
        """
        return try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: Data(json.utf8))
    }

    private func applicationEnvelope(
        ciphertextJSON: String,
        eventId: String = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        messageId: String = "message-1",
        createdAt: String = "2026-08-06T10:00:00.123456Z",
        mlsEpoch: Int? = nil
    ) throws -> E2eSyncEventEnvelope {
        let epochField = mlsEpoch.map { "\"mls_epoch\": \($0)," } ?? ""
        let json = """
        {
          "event_id": "\(eventId)",
          "created_at": "\(createdAt)",
          "type": "application",
          "data": {
            "id": "\(messageId)",
            "type": "regular",
            "mls_ciphertext": \(ciphertextJSON),
            \(epochField)
            "content_type": "text/plain",
            "created_at": "\(createdAt)"
          }
        }
        """
        return try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: Data(json.utf8))
    }

    private func protocolEnvelope(
        eventId: String,
        createdAt: String,
        epoch: Int = 2,
        type: String = "commit",
        userId: String = "sender",
        deviceId: String? = nil
    ) throws -> E2eSyncEventEnvelope {
        let deviceIdField = deviceId.map { ",\n            \"device_id\": \"\($0)\"" } ?? ""
        let json = """
        {
          "event_id": "\(eventId)",
          "created_at": "\(createdAt)",
          "type": "protocol",
          "data": {
            "epoch": \(epoch),
            "user": {"id": "\(userId)", "project_id": "project"},
            "type": "\(type)",
            "commit": "AA==",
            "created_at": "\(createdAt)"\(deviceIdField)
          }
        }
        """
        return try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: Data(json.utf8))
    }

    private func close(_ databases: [DatabaseContainer]) throws {
        for container in databases {
            for context in container.allContext {
                context.performAndWait { context.reset() }
            }
            for persistentStore in container.persistentStoreCoordinator.persistentStores {
                try container.persistentStoreCoordinator.remove(persistentStore)
            }
        }
    }

    func testPageAndFetchCursorArePersistedAtomically() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try envelope()
        let cursor = ScopeSyncCursorPayload(
            createdAt: event.createdAtRaw,
            eventId: event.eventId
        )

        let result = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: true,
            nextCursor: cursor
        )

        XCTAssertEqual(result.insertedEvents.map(\.eventId), [event.eventId])
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), cursor)
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId), [event.eventId])
        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
    }

    func testSamePageIsIdempotent() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try envelope()
        let cursor = ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)

        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: cursor
        )
        let duplicate = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: cursor
        )

        XCTAssertTrue(duplicate.insertedEvents.isEmpty)
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).count, 1)
    }

    func testDualIndexApplicationAliasDoesNotBlockSubsequentPageOrReplaceStoredEnvelope() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        let id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let original = try applicationEnvelope(ciphertextJSON: #""AAEC""#, messageId: id)
        var raw = try JSONDecoder().decode(RawJSON.self, from: original.rawEnvelope)
        raw["created_at"] = "2026-08-06T10:00:00.123470Z"
        let alias = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: JSONEncoder().encode(raw))
        let tail = try applicationEnvelope(ciphertextJSON: #""AQID""#, eventId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", messageId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", createdAt: "2026-08-06T10:00:01.123456Z")
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [original], hasMore: true, nextCursor: ScopeSyncCursorPayload(createdAt: original.createdAtRaw, eventId: original.eventId))
        let cursor = ScopeSyncCursorPayload(createdAt: tail.createdAtRaw, eventId: tail.eventId)
        let result = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [alias, tail], hasMore: false, nextCursor: cursor)
        XCTAssertEqual(result.insertedEvents.map(\.eventId), [tail.eventId])
        let pending = try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid)
        XCTAssertEqual(pending.count, 2)
        XCTAssertEqual(pending.first?.rawEnvelope, original.rawEnvelope)
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), cursor)
        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
    }

    func testDualIndexAliasesWithinOnePageProduceOneDurableApplication() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        let id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let original = try applicationEnvelope(ciphertextJSON: #""AAEC""#, messageId: id)
        var raw = try JSONDecoder().decode(RawJSON.self, from: original.rawEnvelope)
        raw["created_at"] = "2026-08-06T10:00:00.123470Z"
        let alias = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: JSONEncoder().encode(raw))
        let cursor = ScopeSyncCursorPayload(createdAt: alias.createdAtRaw, eventId: alias.eventId)
        let result = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [original, alias], hasMore: false, nextCursor: cursor)
        XCTAssertEqual(result.insertedEvents.count, 1)
        XCTAssertEqual(result.backlog.insertedEventCount, 1)
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.rawEnvelope), [original.rawEnvelope])
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), cursor)
    }

    func testConflictingApplicationAliasWithinOnePageDoesNotAdvanceCursor() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        let id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let first = try applicationEnvelope(ciphertextJSON: #""AAEC""#, messageId: id)
        let changed = try applicationEnvelope(ciphertextJSON: #""AAED""#, messageId: id)
        XCTAssertThrowsError(try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [first, changed], hasMore: false, nextCursor: ScopeSyncCursorPayload(createdAt: changed.createdAtRaw, eventId: changed.eventId)))
        XCTAssertNil(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid))
        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
    }

    func testDurableReplayPreservesBellboyKindRankAtSameTimestamp() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let createdAt = "2026-08-06T10:00:00.123456Z"
        let application = try applicationEnvelope(ciphertextJSON: #""AAEC""#)
        let protocolEvent = try protocolEnvelope(
            eventId: "ffffffff-ffff-4fff-8fff-ffffffffffff",
            createdAt: createdAt
        )

        // The application UUID sorts first lexically. Bellboy's kind rank must still place the
        // protocol event first after the durable store is reopened/reloaded.
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [protocolEvent, application],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [protocolEvent.eventId, application.eventId]
        )
        XCTAssertThrowsError(
            try store.markApplied(
                accountId: accountId,
                scopeCid: scopeCid,
                envelope: application
            )
        ) { error in
            XCTAssertEqual(
                error as? E2eeDurableInboxError,
                .outOfOrderApply(
                    expectedEventId: protocolEvent.eventId,
                    actualEventId: application.eventId
                )
            )
        }
    }

    func testDurablePrefixIsBoundedAndPreservesKindRank() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let createdAt = "2026-08-06T10:00:00.123456Z"
        let firstApplication = try applicationEnvelope(
            ciphertextJSON: #""AAEC""#,
            eventId: "00000000-0000-4000-8000-000000000001",
            createdAt: createdAt
        )
        let secondApplication = try applicationEnvelope(
            ciphertextJSON: #""AAEC""#,
            eventId: "00000000-0000-4000-8000-000000000002",
            createdAt: createdAt
        )
        let protocolEvent = try protocolEnvelope(
            eventId: "ffffffff-ffff-4fff-8fff-ffffffffffff",
            createdAt: createdAt
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [firstApplication, secondApplication, protocolEvent],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertEqual(
            try store.loadPendingPrefix(
                accountId: accountId,
                scopeCid: scopeCid,
                limit: 2
            ).map(\.eventId),
            [protocolEvent.eventId, firstApplication.eventId]
        )
    }

    func testLegacyArrayAndBase64EventAreTheSameDurableEvent() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let legacyEvent = try applicationEnvelope(ciphertextJSON: "[0,1,2]")
        let base64Event = try applicationEnvelope(ciphertextJSON: #""AAEC""#)
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [legacyEvent],
            hasMore: false,
            nextCursor: nil
        )

        // Simulate a row written by an older SDK before canonical raw-envelope persistence.
        let legacyRaw = Data("""
        {
          "event_id": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
          "created_at": "2026-08-06T10:00:00.123456Z",
          "type": "application",
          "data": {
            "id": "message-1",
            "type": "regular",
            "mls_ciphertext": [0,1,2],
            "content_type": "text/plain",
            "created_at": "2026-08-06T10:00:00.123456Z"
          }
        }
        """.utf8)
        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext,
                  let row = try E2eeInboxEventDTO.load(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    eventId: legacyEvent.eventId,
                    context: context
                  ) else {
                return XCTFail("Expected durable inbox row")
            }
            row.rawEnvelope = legacyRaw
        }

        let duplicate = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [base64Event],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertTrue(duplicate.insertedEvents.isEmpty)
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).count, 1)
        database.writableContext.performAndWait {
            let stored = try? E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: legacyEvent.eventId,
                context: database.writableContext
            )?.rawEnvelope
            XCTAssertEqual(stored, base64Event.rawEnvelope)
        }
    }

    func testRecoveredOldCommitPreservesFutureFetchAndApplyCursor() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        let newer = try envelope(createdAt: "2026-10-08T10:00:00.123456Z")
        let future = ScopeSyncCursorPayload(createdAt: "2026-10-08T10:00:00.123456Z", eventId: newer.eventId)
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid,
                                  events: [newer], hasMore: false, nextCursor: future)
        try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: newer)
        let old = try envelope(eventId: "22222222-2222-4222-8222-222222222222", createdAt: "2026-09-19T10:00:00.123456Z")
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid,
                                  events: [old], hasMore: false, nextCursor: nil)
        XCTAssertThrowsError(try store.markRecoveredCommitApplied(accountId: accountId, scopeCid: scopeCid, eventId: old.eventId))
        let hash = Data(repeating: 0xa5, count: 32)
        try store.markCommitProofPersisted(accountId: accountId, scopeCid: scopeCid, eventId: old.eventId, ciphertextHash: hash, targetEpoch: 2)
        XCTAssertThrowsError(try store.markRecoveredCommitApplied(accountId: accountId, scopeCid: scopeCid, eventId: old.eventId))
        try store.markCommitStatePersisted(accountId: accountId, scopeCid: scopeCid, eventId: old.eventId, ciphertextHash: hash, targetEpoch: 2)
        try store.markRecoveredCommitApplied(accountId: accountId, scopeCid: scopeCid, eventId: old.eventId)
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), future)
        XCTAssertEqual(try store.applyCursor(accountId: accountId, scopeCid: scopeCid), future)
        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
    }

    func testCommitProofPersistsBeforeMlsStateMarker() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        let event = try envelope()
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: nil
        )
        let ciphertextHash = Data(repeating: 0xa5, count: 32)

        try store.markCommitProofPersisted(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            ciphertextHash: ciphertextHash,
            targetEpoch: 42
        )
        XCTAssertEqual(
            try store.commitPersistenceProof(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId
            ),
            .init(
                ciphertextHash: ciphertextHash,
                targetEpoch: 42,
                mlsStatePersisted: false
            )
        )

        try store.markCommitStatePersisted(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            ciphertextHash: ciphertextHash,
            targetEpoch: 42
        )
        XCTAssertEqual(
            try store.commitPersistenceProof(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId
            ),
            .init(
                ciphertextHash: ciphertextHash,
                targetEpoch: 42,
                mlsStatePersisted: true
            )
        )
    }

    func testCommitProofRejectsHashAndEpochMismatch() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        let event = try envelope()
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: nil
        )
        let ciphertextHash = Data(repeating: 0xa5, count: 32)
        try store.markCommitProofPersisted(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            ciphertextHash: ciphertextHash,
            targetEpoch: 42
        )

        XCTAssertThrowsError(
            try store.markCommitProofPersisted(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId,
                ciphertextHash: Data(repeating: 0x5a, count: 32),
                targetEpoch: 42
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .protocolCommitProofMismatch(eventId: event.eventId)
            )
        }
        XCTAssertThrowsError(
            try store.markCommitStatePersisted(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId,
                ciphertextHash: ciphertextHash,
                targetEpoch: 43
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .protocolCommitProofMismatch(eventId: event.eventId)
            )
        }
    }

    func testHistoricalCommitIsAtomicallySupersededAndResolvesRepair() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try protocolEnvelope(
            eventId: "11111111-1111-4111-8111-111111111111",
            createdAt: "2026-08-06T10:00:00.123456Z"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: nil
        )
        try store.recordRepairIssue(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            category: "epoch_mismatch",
            details: "local=4,event=2"
        )
        let ciphertextHash = Data(repeating: 0xc4, count: 32)

        try store.markCommitSuperseded(
            accountId: accountId,
            scopeCid: scopeCid,
            envelope: event,
            ciphertextHash: ciphertextHash,
            targetEpoch: 2
        )

        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
        XCTAssertEqual(
            try store.applyCursor(accountId: accountId, scopeCid: scopeCid),
            ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)
        )
        XCTAssertEqual(
            try store.commitPersistenceProof(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId
            ),
            .init(
                ciphertextHash: ciphertextHash,
                targetEpoch: 2,
                mlsStatePersisted: false
            )
        )

        var failureCategory: String?
        var unresolvedRepairCount = -1
        database.writableContext.performAndWait {
            failureCategory = try? E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId,
                context: database.writableContext
            )?.failureCategory
            let request = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@ AND eventId == %@ AND resolvedAt == nil",
                accountId,
                scopeCid,
                event.eventId
            )
            unresolvedRepairCount = (try? database.writableContext.count(for: request)) ?? -1
        }
        XCTAssertEqual(failureCategory, E2eeDurableInboxStore.supersededCommitCategory)
        XCTAssertEqual(unresolvedRepairCount, 0)

        // Relaunch/replay of the same finalized event is an idempotent no-op and must not move
        // the apply cursor or mutate the proof.
        try store.markCommitSuperseded(
            accountId: accountId,
            scopeCid: scopeCid,
            envelope: event,
            ciphertextHash: ciphertextHash,
            targetEpoch: 2
        )
        XCTAssertEqual(
            try store.applyCursor(accountId: accountId, scopeCid: scopeCid),
            ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)
        )
    }

    func testSupersededCommitCannotSkipEarlierPendingEvent() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let first = try protocolEnvelope(
            eventId: "11111111-1111-4111-8111-111111111111",
            createdAt: "2026-08-06T10:00:00.000000Z"
        )
        let second = try protocolEnvelope(
            eventId: "22222222-2222-4222-8222-222222222222",
            createdAt: "2026-08-06T10:00:01.000000Z"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [first, second],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertThrowsError(
            try store.markCommitSuperseded(
                accountId: accountId,
                scopeCid: scopeCid,
                envelope: second,
                ciphertextHash: Data(repeating: 0xc4, count: 32),
                targetEpoch: 2
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .outOfOrderApply(expectedEventId: first.eventId, actualEventId: second.eventId)
            )
        }
        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [first.eventId, second.eventId]
        )
        XCTAssertNil(
            try store.commitPersistenceProof(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: second.eventId
            )
        )
    }

    func testSupersededCommitProofMismatchRollsBackApplyState() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try protocolEnvelope(
            eventId: "11111111-1111-4111-8111-111111111111",
            createdAt: "2026-08-06T10:00:00.123456Z"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: nil
        )
        let originalHash = Data(repeating: 0xa5, count: 32)
        try store.markCommitProofPersisted(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            ciphertextHash: originalHash,
            targetEpoch: 2
        )

        XCTAssertThrowsError(
            try store.markCommitSuperseded(
                accountId: accountId,
                scopeCid: scopeCid,
                envelope: event,
                ciphertextHash: Data(repeating: 0x5a, count: 32),
                targetEpoch: 2
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .protocolCommitProofMismatch(eventId: event.eventId)
            )
        }
        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [event.eventId]
        )
        XCTAssertEqual(
            try store.commitPersistenceProof(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId
            ),
            .init(
                ciphertextHash: originalHash,
                targetEpoch: 2,
                mlsStatePersisted: false
            )
        )
    }

    func testDuplicateEventIdWithDifferentPayloadIsRejected() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let original = try envelope(value: 1)
        let changed = try envelope(value: 2)

        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [original],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertThrowsError(
            try store.persistPage(
                accountId: accountId,
                scopeCid: scopeCid,
                events: [changed],
                hasMore: false,
                nextCursor: nil
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .duplicateEventPayloadMismatch(eventId: original.eventId)
            )
        }
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).count, 1)
    }

    func testHasMoreRequiresAuthoritativeNextCursor() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        XCTAssertThrowsError(
            try store.persistPage(
                accountId: accountId,
                scopeCid: scopeCid,
                events: [try envelope()],
                hasMore: true,
                nextCursor: nil
            )
        ) {
            XCTAssertEqual($0 as? E2eeDurableInboxError, .invalidPagination(scopeCid: scopeCid))
        }
    }

    func testFilteredEmptyPageAllowsAdvancingNextCursorWhenExplicitlyPermitted() throws {
        let store = E2eeDurableInboxStore(database: try makeDatabase())
        let advanced = ScopeSyncCursorPayload(
            createdAt: "2026-08-06T10:05:00.000000Z",
            eventId: "33333333-3333-4333-8333-333333333333"
        )

        // Default strict contract still rejects an unreferenced nextCursor when events is empty.
        XCTAssertThrowsError(
            try store.persistPage(
                accountId: accountId,
                scopeCid: scopeCid,
                events: [],
                hasMore: true,
                nextCursor: advanced
            )
        ) {
            XCTAssertEqual($0 as? E2eeDurableInboxError, .invalidPagination(scopeCid: scopeCid))
        }

        // Filtered-page advancement is permitted once materialization retries are exhausted.
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [],
            hasMore: true,
            nextCursor: advanced,
            allowFilteredNextCursor: true
        )
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), advanced)
    }

    func testBacklogWarningSnapshotAtSoftThreshold() throws {
        let store = E2eeDurableInboxStore(
            database: try makeDatabase(),
            limits: .init(
                scopeWarningCount: 2,
                scopeMaximumCount: 3,
                accountWarningCount: 10,
                accountMaximumCount: 20,
                pageMaximumRawBytes: 1_024 * 1_024
            )
        )
        let first = try envelope()
        let second = try envelope(
            eventId: "22222222-2222-4222-8222-222222222222",
            createdAt: "2026-08-06T10:00:01.000000Z"
        )

        let result = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [first, second],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertEqual(result.backlog.scopePendingCount, 2)
        XCTAssertEqual(result.backlog.accountPendingCount, 2)
        XCTAssertEqual(result.backlog.insertedEventCount, 2)
        XCTAssertEqual(result.backlog.pageRawBytes, first.rawEnvelope.count + second.rawEnvelope.count)
        XCTAssertTrue(result.backlog.warningThresholdExceeded)
    }

    func testScopeBacklogHardLimitRejectsWholePageAndCursor() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(
            database: database,
            limits: .init(
                scopeWarningCount: 2,
                scopeMaximumCount: 3,
                accountWarningCount: 10,
                accountMaximumCount: 20,
                pageMaximumRawBytes: 1_024 * 1_024
            )
        )
        let first = try envelope()
        let second = try envelope(
            eventId: "22222222-2222-4222-8222-222222222222",
            createdAt: "2026-08-06T10:00:01.000000Z"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [first, second],
            hasMore: false,
            nextCursor: nil
        )

        let third = try envelope(
            eventId: "33333333-3333-4333-8333-333333333333",
            createdAt: "2026-08-06T10:00:02.000000Z"
        )
        let fourth = try envelope(
            eventId: "44444444-4444-4444-8444-444444444444",
            createdAt: "2026-08-06T10:00:03.000000Z"
        )
        let rejectedCursor = ScopeSyncCursorPayload(
            createdAt: fourth.createdAtRaw,
            eventId: fourth.eventId
        )

        XCTAssertThrowsError(
            try store.persistPage(
                accountId: accountId,
                scopeCid: scopeCid,
                events: [third, fourth],
                hasMore: true,
                nextCursor: rejectedCursor
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .backlogLimitExceeded(
                    scopeCid: scopeCid,
                    scopePending: 4,
                    accountPending: 4
                )
            )
        }
        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [first.eventId, second.eventId]
        )
        XCTAssertNil(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid))
    }

    func testAccountBacklogHardLimitAppliesAcrossScopes() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(
            database: database,
            limits: .init(
                scopeWarningCount: 10,
                scopeMaximumCount: 10,
                accountWarningCount: 2,
                accountMaximumCount: 3,
                pageMaximumRawBytes: 1_024 * 1_024
            )
        )
        let first = try envelope()
        let second = try envelope(
            eventId: "22222222-2222-4222-8222-222222222222",
            createdAt: "2026-08-06T10:00:01.000000Z"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [first, second],
            hasMore: false,
            nextCursor: nil
        )

        let otherScope = "team:project:durable-inbox-2"
        let third = try envelope(
            eventId: "33333333-3333-4333-8333-333333333333",
            createdAt: "2026-08-06T10:00:02.000000Z"
        )
        let fourth = try envelope(
            eventId: "44444444-4444-4444-8444-444444444444",
            createdAt: "2026-08-06T10:00:03.000000Z"
        )

        XCTAssertThrowsError(
            try store.persistPage(
                accountId: accountId,
                scopeCid: otherScope,
                events: [third, fourth],
                hasMore: false,
                nextCursor: nil
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .backlogLimitExceeded(
                    scopeCid: otherScope,
                    scopePending: 2,
                    accountPending: 4
                )
            )
        }
        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: otherScope).isEmpty)
    }

    func testOversizedRawPageIsRejectedBeforePersistence() throws {
        let database = try makeDatabase()
        let event = try envelope()
        let maximumRawBytes = event.rawEnvelope.count - 1
        let store = E2eeDurableInboxStore(
            database: database,
            limits: .init(
                scopeWarningCount: 10,
                scopeMaximumCount: 20,
                accountWarningCount: 20,
                accountMaximumCount: 40,
                pageMaximumRawBytes: maximumRawBytes
            )
        )

        XCTAssertThrowsError(
            try store.persistPage(
                accountId: accountId,
                scopeCid: scopeCid,
                events: [event],
                hasMore: false,
                nextCursor: nil
            )
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .pageTooLarge(
                    scopeCid: scopeCid,
                    rawBytes: event.rawEnvelope.count,
                    maximumRawBytes: maximumRawBytes
                )
            )
        }
        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
    }

    func testPageFailureRollsBackNewEventsAndFetchCursor() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let original = try envelope(value: 1)
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [original],
            hasMore: false,
            nextCursor: nil
        )

        let newEvent = try envelope(
            eventId: "22222222-2222-4222-8222-222222222222",
            createdAt: "2026-08-06T10:00:01.000000Z"
        )
        let conflictingDuplicate = try envelope(value: 2)
        let rejectedCursor = ScopeSyncCursorPayload(
            createdAt: newEvent.createdAtRaw,
            eventId: newEvent.eventId
        )

        XCTAssertThrowsError(
            try store.persistPage(
                accountId: accountId,
                scopeCid: scopeCid,
                events: [newEvent, conflictingDuplicate],
                hasMore: false,
                nextCursor: rejectedCursor
            )
        )
        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [original.eventId]
        )
        XCTAssertNil(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid))
    }

    func testPendingEventsLoadInCanonicalOrder() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let later = try envelope(
            eventId: "22222222-2222-4222-8222-222222222222",
            createdAt: "2026-08-06T10:00:01.000000Z"
        )
        let earlier = try envelope(
            eventId: "11111111-1111-4111-8111-111111111111",
            createdAt: "2026-08-06T10:00:00.000000Z"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [later, earlier],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [earlier.eventId, later.eventId]
        )
    }

    func testApplyCursorAdvancesIndependentlyFromFetchCursor() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try envelope()
        let fetchCursor = ScopeSyncCursorPayload(
            createdAt: "2026-08-06T10:00:01.000000Z",
            eventId: "22222222-2222-4222-8222-222222222222"
        )
        let fetchedTail = try envelope(eventId: fetchCursor.eventId, createdAt: fetchCursor.createdAt)
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event, fetchedTail],
            hasMore: false,
            nextCursor: fetchCursor
        )

        try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: event)

        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), fetchCursor)
        XCTAssertEqual(
            try store.applyCursor(accountId: accountId, scopeCid: scopeCid),
            ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)
        )
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId), [fetchedTail.eventId])
    }

    func testRemovedPageAtomicallyClearsScopeDurabilityAndAdvancesRemovedCursor() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try envelope()
        let scopeCursor = ScopeSyncCursorPayload(
            createdAt: event.createdAtRaw,
            eventId: event.eventId
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: scopeCursor
        )
        try store.recordRepairIssue(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            category: "test_repair",
            details: nil
        )

        let removedCursor = RemovedSyncCursorPayload(
            removedAt: "2026-08-06T10:01:00.123456Z",
            eventId: "33333333-3333-4333-8333-333333333333"
        )
        try store.commitRemovedPage(
            accountId: accountId,
            channelCids: [try ChannelId(cid: scopeCid)],
            scopeCids: [scopeCid],
            removalBoundaries: [scopeCid: .init(createdAt: removedCursor.removedAt, eventId: "00000000-0000-0000-0000-000000000000")],
            nextCursor: removedCursor
        )

        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
        let boundary = ScopeSyncCursorPayload(createdAt: removedCursor.removedAt, eventId: "00000000-0000-0000-0000-000000000000")
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), boundary)
        XCTAssertEqual(try store.applyCursor(accountId: accountId, scopeCid: scopeCid), boundary)
        XCTAssertEqual(try store.removedCursor(accountId: accountId), removedCursor)

        var repairCount = -1
        database.writableContext.performAndWait {
            let request = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            request.predicate = NSPredicate(
                format: "accountId == %@ AND scopeCid == %@",
                accountId,
                scopeCid
            )
            repairCount = (try? database.writableContext.count(for: request)) ?? -1
        }
        XCTAssertEqual(repairCount, 0)
    }

    func testRemovalBoundaryKeepsSameTimestampWelcomeFetchableDespiteLaterGlobalTail() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let removedAt = "2026-08-06T10:01:00.123456789Z"
        let boundary = ScopeSyncCursorPayload(createdAt: removedAt, eventId: "00000000-0000-0000-0000-000000000000")
        let globalTail = RemovedSyncCursorPayload(removedAt: "2026-08-06T11:00:00.987654321Z", eventId: "ffffffff-ffff-4fff-8fff-ffffffffffff")
        try store.commitRemovedPage(accountId: accountId, channelCids: [], scopeCids: [scopeCid],
                                    removalBoundaries: [scopeCid: boundary], nextCursor: globalTail)
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), boundary)
        XCTAssertEqual(try store.applyCursor(accountId: accountId, scopeCid: scopeCid), boundary)
        let welcome = try protocolEnvelope(eventId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", createdAt: removedAt, epoch: 2, type: "welcome")
        let welcomeCursor = ScopeSyncCursorPayload(createdAt: welcome.createdAtRaw, eventId: welcome.eventId)
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [welcome], hasMore: false, nextCursor: welcomeCursor)
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId), [welcome.eventId])
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), welcomeCursor)
        XCTAssertEqual(try store.removedCursor(accountId: accountId), globalTail)
    }

    func testMissingRemovalBoundaryCannotDeletePendingInbox() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try envelope()
        let cursor = ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [event], hasMore: false, nextCursor: cursor)
        XCTAssertThrowsError(try store.commitRemovedPage(accountId: accountId, channelCids: [], scopeCids: [scopeCid], removalBoundaries: [:],
            nextCursor: .init(removedAt: "2026-08-06T11:00:00.000Z", eventId: "ffffffff-ffff-4fff-8fff-ffffffffffff")))
        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId), [event.eventId])
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), cursor)
        XCTAssertNil(try store.removedCursor(accountId: accountId))
    }

    func testApplyRejectsSkippingEarlierPendingEvent() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let first = try envelope(
            eventId: "11111111-1111-4111-8111-111111111111",
            createdAt: "2026-08-06T10:00:00.000000Z"
        )
        let second = try envelope(
            eventId: "22222222-2222-4222-8222-222222222222",
            createdAt: "2026-08-06T10:00:01.000000Z"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [first, second],
            hasMore: false,
            nextCursor: nil
        )

        XCTAssertThrowsError(
            try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: second)
        ) {
            XCTAssertEqual(
                $0 as? E2eeDurableInboxError,
                .outOfOrderApply(expectedEventId: first.eventId, actualEventId: second.eventId)
            )
        }
        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [first.eventId, second.eventId]
        )
    }

    func testRepairIssueKeepsEventPendingAndRecordsCategory() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try envelope()
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: nil
        )

        try store.recordRepairIssue(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            category: "epoch_mismatch",
            details: "local=3,event=5"
        )

        XCTAssertEqual(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId), [event.eventId])
        var category: String?
        database.writableContext.performAndWait {
            category = try? E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId,
                context: database.writableContext
            )?.failureCategory
        }
        XCTAssertEqual(category, "epoch_mismatch")
        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
    }

    func testApplicationRepairCanAdvanceCursorWithoutClearingFailureProof() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try applicationEnvelope(ciphertextJSON: #""AAEC""#)
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: nil
        )
        try store.recordRepairIssue(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            category: "application_decrypt_failed",
            details: "test"
        )

        try store.markApplied(
            accountId: accountId,
            scopeCid: scopeCid,
            envelope: event,
            preservingFailure: true
        )

        XCTAssertEqual(
            try store.applyCursor(accountId: accountId, scopeCid: scopeCid),
            ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)
        )
        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
        var category: String?
        database.writableContext.performAndWait {
            category = try? E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId,
                context: database.writableContext
            )?.failureCategory
        }
        XCTAssertEqual(category, "application_decrypt_failed")
    }

    func testApplicationPersistenceProofDoesNotAdvanceCursorBeforeFinalApply() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let event = try applicationEnvelope(ciphertextJSON: #""AAEC""#)
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: nil
        )

        // Simulates a stop after plaintext + OpenMLS provider persistence but before the final
        // durable inbox/apply-cursor transaction.
        try store.markApplicationPersistenceCompleted(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId
        )

        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
        XCTAssertEqual(
            try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [event.eventId]
        )
        database.writableContext.performAndWait {
            let row = try? E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId,
                context: database.writableContext
            )
            XCTAssertEqual(row?.plaintextPersisted, true)
            XCTAssertEqual(row?.mlsStatePersisted, true)
            XCTAssertNil(row?.appliedAt)
        }

        try store.markApplicationDispositionAndApplied(
            accountId: accountId,
            scopeCid: scopeCid,
            envelope: event,
            disposition: .decrypted
        )

        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
        XCTAssertEqual(
            try store.applyCursor(accountId: accountId, scopeCid: scopeCid),
            ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)
        )
    }

    func testPendingPageSurvivesDatabaseReopen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("E2eeDurableInboxStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("chat.sqlite")
        let event = try envelope()
        let cursor = ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)

        let database = try makeDatabase(kind: .onDisk(databaseFileURL: databaseURL))
        let store = E2eeDurableInboxStore(database: database)
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: cursor
        )

        let reopenedDatabase = try makeDatabase(kind: .onDisk(databaseFileURL: databaseURL))
        let reopenedStore = E2eeDurableInboxStore(database: reopenedDatabase)
        XCTAssertEqual(
            try reopenedStore.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [event.eventId]
        )
        XCTAssertEqual(try reopenedStore.fetchCursor(accountId: accountId, scopeCid: scopeCid), cursor)
        XCTAssertNil(try reopenedStore.applyCursor(accountId: accountId, scopeCid: scopeCid))

        try close([database, reopenedDatabase])
        try FileManager.default.removeItem(at: directory)
    }

    func testPreparedExternalJoinReceiptIsDurableAndTyped() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let hash = Data(SHA256.hash(data: Data([0])))

        try store.prepareLocalJoinReceipt(
            accountId: accountId,
            scopeCid: scopeCid,
            epoch: 12,
            commitHash: hash,
            requestDeviceId: "ios-canonical"
        )
        XCTAssertEqual(
            try store.localJoinReceiptProof(accountId: accountId, scopeCid: scopeCid),
            .init(
                commitHash: hash,
                epoch: 12,
                requestDeviceId: "ios-canonical",
                status: .prepared
            )
        )

        try store.markLocalJoinServerAccepted(accountId: accountId, scopeCid: scopeCid)
        XCTAssertEqual(
            try store.localJoinReceiptProof(accountId: accountId, scopeCid: scopeCid)?.status,
            .serverAccepted
        )

        try database.writeAndWait { context in
            guard let context = context as? NSManagedObjectContext else {
                throw ClientError.Unexpected("Core Data writer context is unavailable.")
            }
            let cid = try ChannelId(cid: scopeCid)
            let channel = ChannelDTO.loadOrCreate(cid: cid, context: context, cache: nil)
            channel.createdAt = Date().bridgeDate
            channel.updatedAt = Date().bridgeDate
        }
        try store.markLocalJoinMerged(
            accountId: accountId,
            scopeCid: scopeCid,
            firstDecryptableEpoch: 12
        )
        let appliedCommit = try protocolEnvelope(
            eventId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
            createdAt: "2026-08-06T10:00:01.123456Z",
            epoch: 12,
            type: "external_commit",
            userId: accountId,
            deviceId: "ios-canonical"
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [appliedCommit],
            hasMore: false,
            nextCursor: .init(createdAt: appliedCommit.createdAtRaw, eventId: appliedCommit.eventId)
        )
        try store.markCommitProofPersisted(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: appliedCommit.eventId,
            ciphertextHash: hash,
            targetEpoch: 12
        )
        try store.markCommitStatePersisted(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: appliedCommit.eventId,
            ciphertextHash: hash,
            targetEpoch: 12
        )
        try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: appliedCommit)

        XCTAssertTrue(
            try store.finalizeAppliedLocalJoinReceiptIfPossible(
                accountId: accountId,
                scopeCid: scopeCid
            )
        )
        XCTAssertNil(try store.localJoinReceiptProof(accountId: accountId, scopeCid: scopeCid))
        database.writableContext.performAndWait {
            let channel = database.writableContext.channel(cid: try! ChannelId(cid: scopeCid))
            XCTAssertEqual(channel?.mlsFirstDecryptableEpoch?.int64Value, 12)
            XCTAssertEqual(channel?.mlsFirstDecryptableCursorEventId, appliedCommit.eventId)
        }
    }

    func testSupersededExternalJoinReceiptRequiresExactInstalledWitnessWithoutMovingCursors() throws {
        let database = try makeDatabase(), store = E2eeDurableInboxStore(database: database)
        let hash = Data(SHA256.hash(data: Data([0])))
        try database.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let channel = ChannelDTO.loadOrCreate(cid: try ChannelId(cid: self.scopeCid), context: context, cache: nil)
            channel.createdAt = Date().bridgeDate; channel.updatedAt = Date().bridgeDate
        }
        try store.prepareLocalJoinReceipt(accountId: accountId, scopeCid: scopeCid, epoch: 12,
            commitHash: hash, requestDeviceId: "installed-device")
        try store.markLocalJoinServerAccepted(accountId: accountId, scopeCid: scopeCid)
        try store.markLocalJoinMerged(accountId: accountId, scopeCid: scopeCid, firstDecryptableEpoch: 12)
        let event = try protocolEnvelope(eventId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
            createdAt: "2026-08-06T10:00:01.123456Z", epoch: 12, type: "external_commit",
            userId: accountId, deviceId: "installed-device")
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [event], hasMore: false,
            nextCursor: .init(createdAt: event.createdAtRaw, eventId: event.eventId))
        try store.markCommitSuperseded(accountId: accountId, scopeCid: scopeCid, envelope: event,
            ciphertextHash: hash, targetEpoch: 12)
        let fetch = try store.fetchCursor(accountId: accountId, scopeCid: scopeCid)
        let apply = try store.applyCursor(accountId: accountId, scopeCid: scopeCid)
        let receipt = try XCTUnwrap(store.localJoinReceiptProof(accountId: accountId, scopeCid: scopeCid))
        XCTAssertFalse(try store.finalizeAppliedLocalJoinReceiptIfPossible(accountId: accountId, scopeCid: scopeCid))
        let mismatched = E2eeDurableInboxStore.LocalJoinReceiptProof(commitHash: Data(repeating: 1, count: 32),
            epoch: 12, requestDeviceId: "installed-device", status: .merged)
        XCTAssertFalse(try store.finalizeAppliedLocalJoinReceiptIfPossible(accountId: accountId, scopeCid: scopeCid,
            installedWitness: .init(receipt: mismatched, generation: 0, groupId: nil)))
        XCTAssertFalse(try store.finalizeAppliedLocalJoinReceiptIfPossible(accountId: accountId, scopeCid: scopeCid,
            installedWitness: .init(receipt: receipt, generation: 1, groupId: Data([1]))))
        XCTAssertEqual(try store.commitPersistenceProof(accountId: accountId, scopeCid: scopeCid, eventId: event.eventId)?.mlsStatePersisted, false)
        XCTAssertTrue(try store.finalizeAppliedLocalJoinReceiptIfPossible(accountId: accountId, scopeCid: scopeCid,
            installedWitness: .init(receipt: receipt, generation: 0, groupId: nil)))
        XCTAssertNil(try store.localJoinReceiptProof(accountId: accountId, scopeCid: scopeCid))
        XCTAssertEqual(try store.commitPersistenceProof(accountId: accountId, scopeCid: scopeCid, eventId: event.eventId)?.mlsStatePersisted, true)
        XCTAssertEqual(try store.localJoinBoundary(accountId: accountId, scopeCid: scopeCid)?.eventId, event.eventId)
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), fetch)
        XCTAssertEqual(try store.applyCursor(accountId: accountId, scopeCid: scopeCid), apply)
        XCTAssertFalse(try store.finalizeAppliedLocalJoinReceiptIfPossible(accountId: accountId, scopeCid: scopeCid))
    }

    func testHistoricalApplicationRunAdvancesCursorInOneBatch() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let first = try applicationEnvelope(
            ciphertextJSON: #""AA==""#,
            eventId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            messageId: "historical-1",
            createdAt: "2026-08-06T10:00:00.000000Z",
            mlsEpoch: 3
        )
        let second = try applicationEnvelope(
            ciphertextJSON: #""AQ==""#,
            eventId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            messageId: "historical-2",
            createdAt: "2026-08-06T10:00:01.000000Z",
            mlsEpoch: 4
        )
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [first, second],
            hasMore: false,
            nextCursor: .init(createdAt: second.createdAtRaw, eventId: second.eventId)
        )

        try store.markApplicationDispositionsAndApplied(
            accountId: accountId,
            scopeCid: scopeCid,
            applications: [
                (first, .preJoinHistorical),
                (second, .preJoinHistorical)
            ]
        )

        XCTAssertTrue(try store.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).isEmpty)
        XCTAssertEqual(
            try store.applyCursor(accountId: accountId, scopeCid: scopeCid),
            .init(createdAt: second.createdAtRaw, eventId: second.eventId)
        )
        database.writableContext.performAndWait {
            for event in [first, second] {
                let row = try? E2eeInboxEventDTO.load(
                    accountId: accountId,
                    scopeCid: scopeCid,
                    eventId: event.eventId,
                    context: database.writableContext
                )
                XCTAssertEqual(
                    row?.applicationDisposition,
                    E2eeApplicationDisposition.preJoinHistorical.rawValue
                )
            }
        }
    }

    func testNormalizationResolvesLegacyRepairWithoutDeletingHistoricalEnvelope() throws {
        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let json = """
        {
          "event_id": "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
          "created_at": "2026-08-06T10:00:00.123456Z",
          "type": "application",
          "data": {
            "id": "historical-message",
            "type": "regular",
            "mls_ciphertext": "AA==",
            "mls_epoch": 4,
            "content_type": "text/plain",
            "created_at": "2026-08-06T10:00:00.123456Z"
          }
        }
        """
        let event = try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: Data(json.utf8))
        _ = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: .init(createdAt: event.createdAtRaw, eventId: event.eventId)
        )
        try store.recordRepairIssue(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: event.eventId,
            category: "application_decrypt_failed",
            details: "TooDistantInThePast"
        )
        try store.markApplied(
            accountId: accountId,
            scopeCid: scopeCid,
            envelope: event,
            preservingFailure: true
        )

        try store.normalizePreJoinHistoricalApplications(
            accountId: accountId,
            scopeCid: scopeCid,
            firstDecryptableEpoch: 5
        )

        database.writableContext.performAndWait {
            let stored = try? E2eeInboxEventDTO.load(
                accountId: accountId,
                scopeCid: scopeCid,
                eventId: event.eventId,
                context: database.writableContext
            )
            XCTAssertEqual(stored?.applicationDisposition, E2eeApplicationDisposition.preJoinHistorical.rawValue)
            XCTAssertNil(stored?.failureCategory)
            XCTAssertFalse(stored?.rawEnvelope.isEmpty ?? true)

            let repairs = NSFetchRequest<E2eeRepairIssueDTO>(entityName: E2eeRepairIssueDTO.entityName)
            repairs.predicate = NSPredicate(format: "eventId == %@", event.eventId)
            XCTAssertNotNil(try? database.writableContext.fetch(repairs).first?.resolvedAt)
        }
    }

    func testTypedNoMatchingKeyPackagePrerequisiteIsIdempotentAndSurvivesRestart() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("E2eeJoinPrerequisiteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("chat.sqlite")

        let initialDatabase = try makeDatabase(kind: .onDisk(databaseFileURL: databaseURL))
        let initialStore = E2eeDurableInboxStore(database: initialDatabase)
        try initialStore.recordNoMatchingKeyPackageJoinPrerequisite(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: "99999999-9999-4999-8999-999999999999"
        )
        try initialStore.recordNoMatchingKeyPackageJoinPrerequisite(
            accountId: accountId,
            scopeCid: scopeCid,
            eventId: "99999999-9999-4999-8999-999999999999"
        )
        XCTAssertTrue(
            try initialStore.hasNoMatchingKeyPackageJoinPrerequisite(
                accountId: accountId,
                scopeCid: scopeCid
            )
        )
        try close([initialDatabase])

        let reopenedDatabase = try makeDatabase(kind: .onDisk(databaseFileURL: databaseURL))
        let reopenedStore = E2eeDurableInboxStore(database: reopenedDatabase)
        XCTAssertTrue(
            try reopenedStore.hasNoMatchingKeyPackageJoinPrerequisite(
                accountId: accountId,
                scopeCid: scopeCid
            )
        )
        try reopenedStore.clearNoMatchingKeyPackageJoinPrerequisite(
            accountId: accountId,
            scopeCid: scopeCid
        )
        XCTAssertFalse(
            try reopenedStore.hasNoMatchingKeyPackageJoinPrerequisite(
                accountId: accountId,
                scopeCid: scopeCid
            )
        )

        try close([reopenedDatabase])
        try FileManager.default.removeItem(at: directory)
    }

    func testVersionTwoStoreLightweightMigratesToCurrentDurabilitySchema() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("E2eeDurabilityMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("chat.sqlite")

        let modelDirectory = try XCTUnwrap(
            Bundle.ermisChat.url(forResource: "ErmisChatModel", withExtension: "momd")
        )
        let versionTwoURL = modelDirectory.appendingPathComponent("ErmisChatModel 2.mom")
        let versionTwoModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: versionTwoURL))
        let oldCoordinator = NSPersistentStoreCoordinator(managedObjectModel: versionTwoModel)
        let oldStore = try oldCoordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: databaseURL,
            options: nil
        )
        try oldCoordinator.remove(oldStore)

        let migratedDatabase = try makeDatabase(kind: .onDisk(databaseFileURL: databaseURL))
        let durabilityStore = E2eeDurableInboxStore(database: migratedDatabase)
        let event = try envelope()
        _ = try durabilityStore.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [event],
            hasMore: false,
            nextCursor: ScopeSyncCursorPayload(createdAt: event.createdAtRaw, eventId: event.eventId)
        )
        XCTAssertEqual(
            try durabilityStore.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId),
            [event.eventId]
        )

        try close([migratedDatabase])
        try FileManager.default.removeItem(at: directory)
    }
    private func generationWelcome() throws -> E2eSyncEventEnvelope {
        let object: [String: Any] = ["event_id":"00000000-0000-4000-8000-000000000000","created_at":"2026-10-19T00:00:00Z","type":"protocol",
            "data":["epoch":1,"user":["id":"founder","project_id":"project"],"type":"welcome","created_at":"2026-10-19T00:00:00Z","group_generation":1,"group_id":"AQID","target_user_ids":[accountId],"target_device_ids":["ios-device"],"welcome":"AA==","ratchet_tree":"AA=="]]
        return try JSONDecoder.default.decode(E2eSyncEventEnvelope.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testLongHistoryWelcomeContinuationPersistsAcrossReopenAndTimestampTies() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite")
        let database = try makeDatabase(kind: .onDisk(databaseFileURL: url))
        let store = E2eeDurableInboxStore(database: database)
        let welcome = try generationWelcome()
        let tail = try (1...250).map { try envelope(eventId: String(format: "00000000-0000-4000-8000-%012d", $0), createdAt: welcome.createdAtRaw) }
        let events = [welcome] + tail
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: events, hasMore: false, nextCursor: nil)
        for event in events { try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: event) }
        let realCursor = try store.applyCursor(accountId: accountId, scopeCid: scopeCid)
        // Legacy store has no pointer. First invocation can inspect only100 rows.
        var continuations = 0
        XCTAssertNil(try store.installedWelcomeBoundary(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device", onContinuation: { continuations += 1 }))
        XCTAssertEqual(continuations, 1)
        try close([database])
        let reopened = try makeDatabase(kind: .onDisk(databaseFileURL: url))
        let reader = E2eeDurableInboxStore(database: reopened)
        XCTAssertNil(try reader.installedWelcomeBoundary(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device"))
        XCTAssertEqual(try reader.installedWelcomeBoundary(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device")?.eventId, welcome.eventId)
        XCTAssertEqual(try reader.applyCursor(accountId: accountId, scopeCid: scopeCid), realCursor)
        try close([reopened])
        let hot = try makeDatabase(kind: .onDisk(databaseFileURL: url))
        XCTAssertEqual(try E2eeDurableInboxStore(database: hot).installedWelcomeBoundary(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device")?.eventId, welcome.eventId)
        try close([hot])
    }

    func testAppliedWelcomeSeedsExactPointerAndCorruptPartialPointerFailsClosed() throws {
        let database = try makeDatabase(), store = E2eeDurableInboxStore(database: database)
        let event = try generationWelcome()
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [event], hasMore: false, nextCursor: nil)
        try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: event, installedWelcomeDeviceId: "ios-device")
        XCTAssertEqual(try store.installedWelcomeBoundary(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device")?.eventId, event.eventId)
        let key = try E2eeDurableInboxStore.welcomeBoundaryScope(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device")
        try database.writeAndWait { context in
            let context = try XCTUnwrap(context as? NSManagedObjectContext)
            let pointer = try XCTUnwrap(E2eeSyncCheckpointDTO.load(accountId: self.accountId, scopeCid: key, context: context))
            pointer.applyEventId = "missing"
        }
        XCTAssertThrowsError(try store.installedWelcomeBoundary(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device"))
        try database.writeAndWait { context in
            let context = try XCTUnwrap(context as? NSManagedObjectContext)
            let pointer = try XCTUnwrap(E2eeSyncCheckpointDTO.load(accountId: self.accountId, scopeCid: key, context: context))
            pointer.applyCreatedAt = nil
        }
        XCTAssertThrowsError(try store.installedWelcomeBoundary(accountId: accountId, scopeCid: scopeCid, generation: 1, groupId: Data([1,2,3]), deviceId: "ios-device"))
        XCTAssertNotNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
    }

    func testInstalledWelcomeBoundaryRequiresAppliedExactGenerationGroupAndDevice() throws {
        let database=try makeDatabase(),store=E2eeDurableInboxStore(database:database)
        let object:[String:Any] = ["event_id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","created_at":"2026-10-19T00:00:00Z","type":"protocol",
            "data":["epoch":1,"user":["id":"founder","project_id":"project"],"type":"welcome","created_at":"2026-10-19T00:00:00Z","group_generation":1,"group_id":"AQID","target_user_ids":[accountId],"target_device_ids":["ios-device"],"welcome":"AA==","ratchet_tree":"AA=="]]
        let event=try JSONDecoder.default.decode(E2eSyncEventEnvelope.self,from:JSONSerialization.data(withJSONObject:object))
        let cursor=ScopeSyncCursorPayload(createdAt:event.createdAtRaw,eventId:event.eventId)
        _ = try store.persistPage(accountId:accountId,scopeCid:scopeCid,events:[event],hasMore:false,nextCursor:cursor)
        let id=Data([1,2,3])
        XCTAssertNil(try store.installedWelcomeBoundary(accountId:accountId,scopeCid:scopeCid,generation:1,groupId:id,deviceId:"ios-device"))
        try store.markApplied(accountId:accountId,scopeCid:scopeCid,envelope:event)
        XCTAssertEqual(try store.installedWelcomeBoundary(accountId:accountId,scopeCid:scopeCid,generation:1,groupId:id,deviceId:"ios-device")?.eventId,event.eventId)
        XCTAssertNil(try store.installedWelcomeBoundary(accountId:accountId,scopeCid:scopeCid,generation:2,groupId:id,deviceId:"ios-device"))
        XCTAssertNil(try store.installedWelcomeBoundary(accountId:accountId,scopeCid:scopeCid,generation:1,groupId:Data([4]),deviceId:"ios-device"))
        XCTAssertNil(try store.installedWelcomeBoundary(accountId:accountId,scopeCid:scopeCid,generation:1,groupId:id,deviceId:"foreign"))
        XCTAssertNil(try store.installedWelcomeBoundary(accountId:"foreign",scopeCid:scopeCid,generation:1,groupId:id,deviceId:"ios-device"))
    }

    private func historicalEdit(epoch: Int? = 5, generation: Int = 0,
                                ciphertext: String = "BAUG") throws -> E2eSyncEventEnvelope {
        var message: [String: Any] = ["id": "97008709-cb2f-4f2e-93fa-c566c1b0cae3", "type": "regular",
            "user": ["id": "sender", "project_id": "project"], "text": "",
            "mls_ciphertext": ciphertext, "group_generation": generation,
            "created_at": "2026-08-06T09:00:00Z", "updated_at": "2026-08-06T10:00:00Z"]
        if let epoch { message["mls_epoch"] = epoch }
        let raw: [String: Any] = ["event_id": "f22d9bb2-4360-465b-b6aa-ab689b08421d", "cid": scopeCid,
            "type": "message_updated", "created_at": "2026-08-06T10:00:00Z",
            "data": ["sender": ["id": "sender", "project_id": "project"],
                     "created_at": "2026-08-06T10:00:00Z", "message": message]]
        return try JSONDecoder.default.decode(E2eSyncEventEnvelope.self,
            from: JSONSerialization.data(withJSONObject: raw))
    }

    private func seedVerifiedEditJoin(_ database: DatabaseContainer, epoch: Int64?) throws {
        try database.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let channel = ChannelDTO.loadOrCreate(cid: try ChannelId(cid: self.scopeCid), context: context, cache: nil)
            channel.createdAt = Date().bridgeDate
            channel.updatedAt = Date().bridgeDate
            channel.mlsFirstDecryptableEpoch = epoch.map { NSNumber(value: $0) }
        }
    }

    func testPreJoinEncryptedEditRetainsHistoryAndLetsLaterEventsProgressAfterReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HistoricalEdit-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.sqlite")
        let database = try makeDatabase(kind: .onDisk(databaseFileURL: url))
        let store = E2eeDurableInboxStore(database: database)
        try seedVerifiedEditJoin(database, epoch: 9)
        let edit = try historicalEdit()
        let next = try envelope(eventId: "ffffffff-ffff-4fff-8fff-ffffffffffff", createdAt: "2026-08-06T10:00:01Z")
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [edit, next], hasMore: false, nextCursor: nil)
        XCTAssertTrue(try store.isPreJoinEncryptedUpdate(accountId: accountId, scopeCid: scopeCid, envelope: edit, generation: 0))
        // The ordinary path still refuses a missing plaintext/ciphertext proof.
        XCTAssertThrowsError(try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preservingFailure: true))
        try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preJoinEncryptedUpdateGeneration: 0)
        try database.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            let row = try XCTUnwrap(E2eeInboxEventDTO.load(accountId: self.accountId, scopeCid: self.scopeCid,
                eventId: edit.eventId, context: context))
            XCTAssertEqual(row.rawEnvelope, edit.rawEnvelope)
            XCTAssertEqual(row.applicationDisposition, E2eeApplicationDisposition.preJoinHistorical.rawValue)
            XCTAssertFalse(row.plaintextPersisted)
            XCTAssertNil(context.message(id: "97008709-cb2f-4f2e-93fa-c566c1b0cae3")?.decryptedMessage)
        }
        try close([database])
        let reopened = try makeDatabase(kind: .onDisk(databaseFileURL: url))
        let reader = E2eeDurableInboxStore(database: reopened)
        XCTAssertEqual(try reader.applyCursor(accountId: accountId, scopeCid: scopeCid)?.eventId, edit.eventId)
        XCTAssertEqual(try reader.loadPendingEvents(accountId: accountId, scopeCid: scopeCid).map(\.eventId), [next.eventId])
        try reader.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: next)
        XCTAssertEqual(try reader.applyCursor(accountId: accountId, scopeCid: scopeCid)?.eventId, next.eventId)
        try close([reopened])
    }

    func testCurrentFutureAndUnknownEpochEditsKeepTheirPlaintextProofRequirement() throws {
        for epoch in [Int?.some(9), .some(10), nil] {
            let database = try makeDatabase(), store = E2eeDurableInboxStore(database: database)
            try seedVerifiedEditJoin(database, epoch: 9)
            let edit = try historicalEdit(epoch: epoch)
            _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [edit], hasMore: false, nextCursor: nil)
            XCTAssertFalse(try store.isPreJoinEncryptedUpdate(accountId: accountId, scopeCid: scopeCid, envelope: edit, generation: 0))
            XCTAssertThrowsError(try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preJoinEncryptedUpdateGeneration: 0))
            XCTAssertThrowsError(try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preservingFailure: true))
            XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
        }
    }

    func testHistoricalEditNeverGuessesAnUnverifiedJoinOrCrossesGeneration() throws {
        let database = try makeDatabase(), store = E2eeDurableInboxStore(database: database)
        let edit = try historicalEdit()
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [edit], hasMore: false, nextCursor: nil)
        try seedVerifiedEditJoin(database, epoch: nil)
        XCTAssertFalse(try store.isPreJoinEncryptedUpdate(accountId: accountId, scopeCid: scopeCid, envelope: edit, generation: 0))
        XCTAssertThrowsError(try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preJoinEncryptedUpdateGeneration: 0))
        try seedVerifiedEditJoin(database, epoch: 9)
        XCTAssertFalse(try store.isPreJoinEncryptedUpdate(accountId: accountId, scopeCid: scopeCid, envelope: edit, generation: 1))
        XCTAssertThrowsError(try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preJoinEncryptedUpdateGeneration: 1))
        XCTAssertNil(try store.applyCursor(accountId: accountId, scopeCid: scopeCid))
    }

    func testHistoricalEditKeepsExactEnvelopeAndPendingOrderChecks() throws {
        let database = try makeDatabase(), store = E2eeDurableInboxStore(database: database)
        try seedVerifiedEditJoin(database, epoch: 9)
        let first = try envelope(createdAt: "2026-08-06T09:59:59Z")
        let edit = try historicalEdit()
        _ = try store.persistPage(accountId: accountId, scopeCid: scopeCid, events: [first, edit], hasMore: false, nextCursor: nil)
        XCTAssertThrowsError(try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preJoinEncryptedUpdateGeneration: 0))
        try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: first)
        let changed = try historicalEdit(ciphertext: "BwgJ")
        XCTAssertThrowsError(try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: changed, preJoinEncryptedUpdateGeneration: 0))
        XCTAssertEqual(try store.applyCursor(accountId: accountId, scopeCid: scopeCid)?.eventId, first.eventId)
        try store.markApplied(accountId: accountId, scopeCid: scopeCid, envelope: edit, preJoinEncryptedUpdateGeneration: 0)
    }

    func testScopeSyncCursorPayloadOrdersFractionalSecondsByInstant() {
        let wholeSecond = ScopeSyncCursorPayload(
            createdAt: "2026-12-07T00:00:00Z",
            eventId: "ffffffff-ffff-4fff-8fff-ffffffffffff"
        )
        let oneMilliLater = ScopeSyncCursorPayload(
            createdAt: "2026-12-07T00:00:00.001Z",
            eventId: "00000000-0000-4000-8000-000000000000"
        )
        XCTAssertTrue(oneMilliLater.isStrictlyAfter(wholeSecond))
        XCTAssertFalse(wholeSecond.isStrictlyAfter(oneMilliLater))

        let nano1 = ScopeSyncCursorPayload(createdAt: "2026-12-07T00:00:00.000000001Z", eventId: "z")
        let nano2 = ScopeSyncCursorPayload(createdAt: "2026-12-07T00:00:00.000000002Z", eventId: "a")
        XCTAssertTrue(nano2.isStrictlyAfter(nano1))
        XCTAssertFalse(nano1.isStrictlyAfter(nano2))

        let utcZero = ScopeSyncCursorPayload(createdAt: "2026-12-07T00:00:00Z", eventId: "aaaa")
        let offsetSameInstantHigherId = ScopeSyncCursorPayload(createdAt: "2026-12-07T07:00:00.000+07:00", eventId: "bbbb")
        XCTAssertTrue(offsetSameInstantHigherId.isStrictlyAfter(utcZero))
        XCTAssertFalse(utcZero.isStrictlyAfter(offsetSameInstantHigherId))

        let malformed = ScopeSyncCursorPayload(createdAt: "not-a-timestamp", eventId: "ffff")
        XCTAssertFalse(malformed.isStrictlyAfter(wholeSecond))
        XCTAssertFalse(wholeSecond.isStrictlyAfter(malformed))
    }

    func testAllowFilteredNextCursorOnlyAppliesToEmptyHasMorePagesAndDecodesFlag() throws {
        let legacyJSON = """
        {"events":[],"has_more":true,"next_cursor":{"created_at":"2026-12-07T00:00:00.001Z","event_id":"11111111-1111-4111-8111-111111111111"}}
        """
        let legacyPayload = try JSONDecoder.default.decode(E2eSyncChannelPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(legacyPayload.filteredCursorSafe)

        let attestedJSON = """
        {"events":[],"has_more":true,"next_cursor":{"created_at":"2026-12-07T00:00:00.001Z","event_id":"11111111-1111-4111-8111-111111111111"},"filtered_cursor_safe":true}
        """
        let attestedPayload = try JSONDecoder.default.decode(E2eSyncChannelPayload.self, from: Data(attestedJSON.utf8))
        XCTAssertTrue(attestedPayload.filteredCursorSafe)

        let database = try makeDatabase()
        let store = E2eeDurableInboxStore(database: database)
        let first = try envelope(eventId: "11111111-1111-4111-8111-111111111111", createdAt: "2026-12-07T00:00:00Z")
        let unseen = ScopeSyncCursorPayload(createdAt: "2026-12-07T00:00:00.001Z", eventId: "22222222-2222-4222-8222-222222222222")

        // Non-empty page must NEVER bypass cursor membership even if allowFilteredNextCursor is true.
        XCTAssertThrowsError(try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [first],
            hasMore: true,
            nextCursor: unseen,
            allowFilteredNextCursor: true
        ))
        // Terminal empty page (hasMore == false) must also fail closed.
        XCTAssertThrowsError(try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [],
            hasMore: false,
            nextCursor: unseen,
            allowFilteredNextCursor: true
        ))
        // Empty hasMore == true page with explicit attestation advances fetchCursor.
        let persisted = try store.persistPage(
            accountId: accountId,
            scopeCid: scopeCid,
            events: [],
            hasMore: true,
            nextCursor: unseen,
            allowFilteredNextCursor: true
        )
        XCTAssertEqual(persisted.fetchCursor, unseen)
        XCTAssertEqual(try store.fetchCursor(accountId: accountId, scopeCid: scopeCid), unseen)
    }

}
