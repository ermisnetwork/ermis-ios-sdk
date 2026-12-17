//
// Copyright 2025 Ermis Inc.
//

import CoreData
import XCTest
@testable import ErmisChat

final class BlockedUserFilterTests: XCTestCase {
    private let projectId = "proj"
    private let currentUserId = "user-a"
    private let blockedUserId = "user-b"
    private let otherUserId = "user-c"

    private func makeDatabase() throws -> DatabaseContainer {
        let database = DatabaseContainer(
            kind: .inMemory,
            shouldResetEphemeralValuesOnStart: false
        )
        let loaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                !database.persistentStoreCoordinator.persistentStores.isEmpty
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 5), .completed)
        return database
    }

    private func close(_ database: DatabaseContainer) throws {
        for context in database.allContext {
            context.performAndWait { context.reset() }
        }
        for store in database.persistentStoreCoordinator.persistentStores {
            try database.persistentStoreCoordinator.remove(store)
        }
    }

    private func decodeContact(userId: String, otherId: String, status: String) throws -> FriendContactPayload {
        let json = """
        {
          "user_id": "\(userId)",
          "other_id": "\(otherId)",
          "project_id": "\(projectId)",
          "relation_status": "\(status)",
          "created_at": "2026-12-17T00:00:00.000Z",
          "updated_at": "2026-12-17T00:00:00.000Z"
        }
        """
        return try JSONDecoder.default.decode(FriendContactPayload.self, from: Data(json.utf8))
    }

    private func makeUser(id userId: String, in context: NSManagedObjectContext) -> UserDTO {
        let user = NSEntityDescription.insertNewObject(forEntityName: "UserDTO", into: context) as! UserDTO
        user.projectId = projectId
        user.id = userId + projectId
        user.setValue(false, forKey: "isOnline")
        user.setValue([String](), forKey: "teams")
        return user
    }

    private func makeCurrentUser(userDTO: UserDTO, in context: NSManagedObjectContext) -> CurrentUserDTO {
        let current = NSEntityDescription.insertNewObject(forEntityName: "CurrentUserDTO", into: context) as! CurrentUserDTO
        current.users = [userDTO]
        userDTO.currentUser = current
        return current
    }

    private func makeChannel(cid: String, type: ChannelType, in context: NSManagedObjectContext) -> ChannelDTO {
        let dto = NSEntityDescription.insertNewObject(forEntityName: "ChannelDTO", into: context) as! ChannelDTO
        let now = Date().bridgeDate
        dto.cid = cid
        dto.typeRawValue = type.rawValue
        dto.createdAt = now
        dto.updatedAt = now
        dto.defaultSortingAt = now
        dto.saveMessage = true
        return dto
    }

    private func makeMessage(
        id: String,
        cid: String,
        channel: ChannelDTO,
        user: UserDTO,
        text: String,
        type: MessageType = .regular,
        createdAt: Date,
        in context: NSManagedObjectContext
    ) -> MessageDTO {
        let msg = NSEntityDescription.insertNewObject(forEntityName: "MessageDTO", into: context) as! MessageDTO
        msg.id = id
        msg.cid = cid
        msg.channel = channel
        msg.user = user
        msg.text = text
        msg.type = type.rawValue
        msg.createdAt = createdAt.bridgeDate
        msg.updatedAt = createdAt.bridgeDate
        msg.defaultSortingKey = createdAt.bridgeDate
        msg.isHardDeleted = false
        msg.isShadowed = false
        msg.isSilent = false
        msg.mentionedAll = false
        msg.latestReactions = []
        msg.ownReactions = []
        msg.reactionCounts = [:]
        msg.reactionScores = [:]
        channel.messages.insert(msg)
        return msg
    }

    // MARK: - Directionality & Pure Filter Rules

    func testExtractBlockedUserIdsEnforcesDirectionality() throws {
        let contacts = [
            try decodeContact(userId: currentUserId, otherId: blockedUserId, status: "blocked"),
            // Reverse direction: user-c blocked currentUserId — MUST NOT hide user-c for currentUserId!
            try decodeContact(userId: otherUserId, otherId: currentUserId, status: "blocked"),
            // Normal friend contact — MUST NOT be included
            try decodeContact(userId: currentUserId, otherId: "user-d", status: "normal"),
            // Self edge case — MUST NOT be included
            try decodeContact(userId: currentUserId, otherId: currentUserId, status: "blocked")
        ]

        let blocked = BlockedUserFilter.extractBlockedUserIds(from: contacts, currentUserId: currentUserId)
        XCTAssertEqual(blocked, [blockedUserId])
    }

    func testGroupFilteringAndSystemMessageExemption() {
        let blocked: Set<String> = [blockedUserId]
        let groupCid = "team:\(projectId):group-1"
        let topicCid = "topic:\(projectId):topic-1"
        let dmCid = "messaging:\(projectId):dm-1"

        XCTAssertTrue(BlockedUserFilter.isGroupChannelCid(groupCid))
        XCTAssertTrue(BlockedUserFilter.isGroupChannelCid(topicCid))
        XCTAssertFalse(BlockedUserFilter.isGroupChannelCid(dmCid))

        // Blocked user's regular messages hidden in team & topic channels
        XCTAssertTrue(BlockedUserFilter.isHiddenBlockedGroupMessage(
            cid: groupCid,
            senderId: blockedUserId,
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))
        XCTAssertTrue(BlockedUserFilter.isHiddenBlockedGroupMessage(
            cid: topicCid,
            senderId: blockedUserId,
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))

        // System messages are NEVER hidden even when authored by a blocked user
        XCTAssertFalse(BlockedUserFilter.isHiddenBlockedGroupMessage(
            cid: groupCid,
            senderId: blockedUserId,
            typeRaw: MessageType.system.rawValue,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))

        // DM channels are excluded from group filtering (DM uses its own channel block UX)
        XCTAssertFalse(BlockedUserFilter.isHiddenBlockedGroupMessage(
            cid: dmCid,
            senderId: blockedUserId,
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))

        // Non-blocked users and self are never hidden
        XCTAssertFalse(BlockedUserFilter.isHiddenBlockedGroupMessage(
            cid: groupCid,
            senderId: otherUserId,
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))
        XCTAssertFalse(BlockedUserFilter.isHiddenBlockedGroupMessage(
            cid: groupCid,
            senderId: currentUserId,
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: [currentUserId],
            currentUserId: currentUserId
        ))
    }

    func testNotificationSuppressionExemptsSystemAndSelf() {
        let blocked: Set<String> = [blockedUserId]
        XCTAssertTrue(BlockedUserFilter.shouldSuppressNotification(
            senderId: blockedUserId,
            isSystemMessage: false,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))
        XCTAssertFalse(BlockedUserFilter.shouldSuppressNotification(
            senderId: blockedUserId,
            isSystemMessage: true,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))
        XCTAssertFalse(BlockedUserFilter.shouldSuppressNotification(
            senderId: otherUserId,
            isSystemMessage: false,
            blockedUserIds: blocked,
            currentUserId: currentUserId
        ))
        XCTAssertFalse(BlockedUserFilter.shouldSuppressNotification(
            senderId: currentUserId,
            isSystemMessage: false,
            blockedUserIds: [currentUserId],
            currentUserId: currentUserId
        ))
    }

    func testSharedAppGroupSnapshotIsolationAndAuthoritativePrecedence() throws {
        let suiteName = "blocked-user-snapshot-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BlockedUserStore()
        store.configurePersistence(
            appGroupIdentifier: nil,
            namespace: "qa-scope-1",
            userId: currentUserId,
            userDefaults: defaults
        )
        store.setBlocked(true, for: blockedUserId)

        // Same namespace + same user sees snapshot (e.g., NSE process cold start)
        let loaded = BlockedUserFilter.loadSharedBlockedUserIds(
            appGroupIdentifier: nil,
            namespace: "qa-scope-1",
            userId: currentUserId,
            userDefaults: defaults
        )
        XCTAssertEqual(loaded, [blockedUserId])

        // Different namespace or different user MUST stay isolated
        XCTAssertTrue(BlockedUserFilter.loadSharedBlockedUserIds(
            appGroupIdentifier: nil,
            namespace: "qa-scope-2",
            userId: currentUserId,
            userDefaults: defaults
        ).isEmpty)
        XCTAssertTrue(BlockedUserFilter.loadSharedBlockedUserIds(
            appGroupIdentifier: nil,
            namespace: "qa-scope-1",
            userId: otherUserId,
            userDefaults: defaults
        ).isEmpty)

        // Authoritative sync replaces store and ignores stale CoreData DM seeds
        store.replace(with: [], authoritative: true)
        XCTAssertFalse(store.mergeSeedIfNotAuthoritative([blockedUserId]))
        XCTAssertTrue(store.blockedUserIds.isEmpty)
        XCTAssertTrue(BlockedUserFilter.loadSharedBlockedUserIds(
            appGroupIdentifier: nil,
            namespace: "qa-scope-1",
            userId: currentUserId,
            userDefaults: defaults
        ).isEmpty)
    }

    // MARK: - Core Data Filtering, Preview, Unread, Pinned & Unblock Restoration

    func testCoreDataGroupTimelinePreviewPinnedUnreadAndUnblockRestoration() throws {
        let database = try makeDatabase()
        defer { try? close(database) }

        let groupCid = "team:\(projectId):group-e2ee"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext else { return }
            let userA = self.makeUser(id: self.currentUserId, in: context)
            let userB = self.makeUser(id: self.blockedUserId, in: context)
            let userC = self.makeUser(id: self.otherUserId, in: context)
            _ = self.makeCurrentUser(userDTO: userA, in: context)

            let group = self.makeChannel(cid: groupCid, type: .team, in: context)
            group.mlsEnabled = true

            let m1 = self.makeMessage(
                id: "m1-other",
                cid: groupCid,
                channel: group,
                user: userC,
                text: "hello from C",
                type: .regular,
                createdAt: baseDate.addingTimeInterval(10),
                in: context
            )
            let m2 = self.makeMessage(
                id: "m2-blocked-system",
                cid: groupCid,
                channel: group,
                user: userB,
                text: "B joined",
                type: .system,
                createdAt: baseDate.addingTimeInterval(20),
                in: context
            )
            let m3 = self.makeMessage(
                id: "m3-blocked-regular",
                cid: groupCid,
                channel: group,
                user: userB,
                text: "secret from B",
                type: .regular,
                createdAt: baseDate.addingTimeInterval(30),
                in: context
            )
            m1.pinnedAt = baseDate.addingTimeInterval(11).bridgeDate
            m3.pinnedAt = baseDate.addingTimeInterval(31).bridgeDate
            group.pinnedMessages = [m1, m3]
            group.previewMessage = m3
            group.lastMessageAt = m3.createdAt
            group.currentlyTypingUsers = [userB, userC]

            // Server reports 2 unread messages since baseDate: m1 (C) + m3 (B)
            let read = NSEntityDescription.insertNewObject(forEntityName: "ChannelReadDTO", into: context) as! ChannelReadDTO
            read.channel = group
            read.user = userA
            read.lastReadAt = baseDate.bridgeDate
            read.unreadMessageCount = 2
            group.reads = [read]
        }

        // Block user-b and await preview recomputation + notification
        let blockedNotified = expectation(description: "blocked notification posted")
        let token1 = NotificationCenter.default.addObserver(
            forName: .ermisBlockedUsersDidChange,
            object: database,
            queue: .main
        ) { _ in
            blockedNotified.fulfill()
        }
        database.setUserBlocked(true, userId: blockedUserId)
        wait(for: [blockedNotified], timeout: 5)
        NotificationCenter.default.removeObserver(token1)

        // Verify filtered timeline, preview, pinned messages, unread count, typing users
        database.viewContext.performAndWait {
            database.viewContext.refreshAllObjects()

            let visible = MessageDTO.load(
                for: groupCid,
                limit: 25,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false,
                context: database.viewContext
            )
            let visibleIds = visible.map(\.id)
            XCTAssertFalse(visibleIds.contains("m3-blocked-regular"), "Blocked user's regular message must be hidden")
            XCTAssertTrue(visibleIds.contains("m1-other"), "Non-blocked user's message must remain visible")
            XCTAssertTrue(visibleIds.contains("m2-blocked-system"), "System message must remain visible")

            // Underlying message MUST still exist in Core Data (MLS/unblock persistence invariant)
            XCTAssertNotNil(MessageDTO.load(id: "m3-blocked-regular", context: database.viewContext))

            let preview = MessageDTO.preview(for: groupCid, context: database.viewContext)
            XCTAssertEqual(preview?.id, "m2-blocked-system", "Preview must fall back past blocked user's regular message")

            let channelDTO = ChannelDTO.load(cid: try! ChannelId(cid: groupCid), context: database.viewContext)
            XCTAssertEqual(channelDTO?.previewMessage?.id, "m2-blocked-system")

            let channel = try? channelDTO?.asModel()
            XCTAssertEqual(channel?.previewMessage?.id, "m2-blocked-system")
            XCTAssertEqual(channel?.pinnedMessages.map(\.id), ["m1-other"])
            XCTAssertEqual(channel?.unreadCount.messages, 1, "Unread count must exclude blocked user's message")
            XCTAssertEqual(channel?.currentlyTypingUsers.map(\.id), [otherUserId])
        }

        // Unblock user-b -> everything restores immediately without network refetch
        let unblockedNotified = expectation(description: "unblocked notification posted")
        let token2 = NotificationCenter.default.addObserver(
            forName: .ermisBlockedUsersDidChange,
            object: database,
            queue: .main
        ) { _ in
            unblockedNotified.fulfill()
        }
        database.setUserBlocked(false, userId: blockedUserId)
        wait(for: [unblockedNotified], timeout: 5)
        NotificationCenter.default.removeObserver(token2)

        database.viewContext.performAndWait {
            database.viewContext.refreshAllObjects()

            let visible = MessageDTO.load(
                for: groupCid,
                limit: 25,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: false,
                context: database.viewContext
            )
            XCTAssertEqual(Set(visible.map(\.id)), ["m1-other", "m2-blocked-system", "m3-blocked-regular"])

            let channelDTO = ChannelDTO.load(cid: try! ChannelId(cid: groupCid), context: database.viewContext)
            let channel = try? channelDTO?.asModel()
            XCTAssertEqual(channel?.previewMessage?.id, "m3-blocked-regular")
            XCTAssertEqual(Set(channel?.pinnedMessages.map(\.id) ?? []), ["m1-other", "m3-blocked-regular"])
            XCTAssertEqual(channel?.unreadCount.messages, 2)
        }
    }

    func testAdjustUnreadCountDoesNotDoubleSubtractWhenLiveWsSkippedBlockedMessage() throws {
        let database = try makeDatabase()
        defer { try? close(database) }

        let groupCid = "team:\(projectId):group-live-unread"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var messages: Set<MessageDTO> = []

        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext else { return }
            let userB = self.makeUser(id: self.blockedUserId, in: context)
            let userC = self.makeUser(id: self.otherUserId, in: context)
            let group = self.makeChannel(cid: groupCid, type: .team, in: context)

            let mC = self.makeMessage(
                id: "mc",
                cid: groupCid,
                channel: group,
                user: userC,
                text: "from C",
                createdAt: baseDate.addingTimeInterval(10),
                in: context
            )
            let mB = self.makeMessage(
                id: "mb",
                cid: groupCid,
                channel: group,
                user: userB,
                text: "from B",
                createdAt: baseDate.addingTimeInterval(20),
                in: context
            )
            messages = [mC, mB]
        }

        database.writableContext.performAndWait {
            // Case 1: Live WS incremented rawUnread for C (1) and skipped B -> rawUnread == 1.
            // Must NOT subtract 1 again and hide C's unread!
            let liveAdjusted = BlockedUserFilter.adjustUnreadCount(
                cid: groupCid,
                rawUnread: 1,
                lastReadAt: baseDate,
                messages: messages,
                blockedUserIds: [blockedUserId],
                currentUserId: currentUserId
            )
            XCTAssertEqual(liveAdjusted, 1)

            // Case 2: Server sync reported rawUnread == 2 (1 from C + 1 from B) -> adjusted == 1.
            let syncAdjusted = BlockedUserFilter.adjustUnreadCount(
                cid: groupCid,
                rawUnread: 2,
                lastReadAt: baseDate,
                messages: messages,
                blockedUserIds: [blockedUserId],
                currentUserId: currentUserId
            )
            XCTAssertEqual(syncAdjusted, 1)
        }
    }

    func testResolveBlockedUserIdsFromDatabaseReadsBlockedDmPeers() throws {
        let database = try makeDatabase()
        defer { try? close(database) }

        let blockedDmCid = "messaging:\(projectId):dm-blocked"
        let normalDmCid = "messaging:\(projectId):dm-normal"

        try database.writeAndWait { session in
            guard let context = session as? NSManagedObjectContext else { return }
            let userA = self.makeUser(id: self.currentUserId, in: context)
            let userB = self.makeUser(id: self.blockedUserId, in: context)
            let userC = self.makeUser(id: self.otherUserId, in: context)

            func addMember(_ user: UserDTO, to channel: ChannelDTO, isBlocked: Bool, isSelf: Bool) {
                let member = NSEntityDescription.insertNewObject(forEntityName: "MemberDTO", into: context) as! MemberDTO
                member.setValue(channel.cid + user.userId, forKey: "id")
                member.channelRoleRaw = MemberRole.owner.rawValue
                member.isBlocked = isBlocked
                member.user = user
                member.channel = channel
                channel.members.insert(member)
                if isSelf { channel.membership = member }
            }

            let dmBlocked = self.makeChannel(cid: blockedDmCid, type: .messaging, in: context)
            addMember(userA, to: dmBlocked, isBlocked: true, isSelf: true)
            addMember(userB, to: dmBlocked, isBlocked: false, isSelf: false)

            // Reverse block: user-c blocked user-a (membership.isBlocked == false on user-a!)
            let dmNormal = self.makeChannel(cid: normalDmCid, type: .messaging, in: context)
            addMember(userA, to: dmNormal, isBlocked: false, isSelf: true)
            addMember(userC, to: dmNormal, isBlocked: true, isSelf: false)
        }

        database.viewContext.performAndWait {
            database.viewContext.refreshAllObjects()
            let resolved = BlockedUserFilter.resolveBlockedUserIdsFromDatabase(
                in: database.viewContext,
                currentUserId: currentUserId
            )
            XCTAssertEqual(resolved, [blockedUserId])
        }
    }
}
