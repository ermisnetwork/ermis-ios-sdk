//
// Copyright 2026 Ermis Inc.
//

import XCTest
@testable import ErmisChat

final class PA2SocialGraphPrivacyAndMlsTests: XCTestCase {

    // MARK: - 1. Call Privacy Error Classification

    func testCallSignalErrorClassifierSeparatesNobodyContactsOnlyAndFriendshipRequired() {
        let nobodyApiError = ErmisApiError(
            type: .inputNotCorrect,
            statusCode: 400,
            message: "recipient does not accept calls"
        )
        let nobodyKind = CallSignalErrorClassifier.classify(ClientError(with: nobodyApiError))
        XCTAssertEqual(nobodyKind, .nobody)
        XCTAssertEqual(nobodyKind.userFacingMessage, "This user does not accept calls.")
        XCTAssertNotEqual(
            nobodyKind.userFacingMessage,
            "Both users must accept the friend invite before calling."
        )

        // Even if paired with code 9, explicit "does not accept calls" MUST stay `.nobody`.
        let nobodyWithCode9 = CallSignalErrorClassifier.classify(
            ermisCode: 9,
            message: "recipient does not accept calls"
        )
        XCTAssertEqual(nobodyWithCode9, .nobody)
        XCTAssertEqual(nobodyWithCode9.userFacingMessage, "This user does not accept calls.")

        let contactsOnlyError = ErmisApiError(
            type: .inputNotCorrect,
            statusCode: 400,
            message: "recipient only accepts calls from contacts"
        )
        let contactsOnlyKind = CallSignalErrorClassifier.classify(ClientError(with: contactsOnlyError))
        XCTAssertEqual(contactsOnlyKind, .contactsOnly)
        XCTAssertEqual(contactsOnlyKind.userFacingMessage, "This user only accepts calls from contacts.")

        let friendshipError = ErmisApiError(
            type: .needAcceptInvite,
            statusCode: 400,
            message: "you have to accept invite first"
        )
        let friendshipKind = CallSignalErrorClassifier.classify(ClientError(with: friendshipError))
        XCTAssertEqual(friendshipKind, .friendshipRequired)
        XCTAssertEqual(
            friendshipKind.userFacingMessage,
            "Both users must accept the friend invite before calling."
        )

        let blockedError = ErmisApiError(
            type: .needUnblockFirst,
            statusCode: 400,
            message: "you have to unblock first"
        )
        XCTAssertEqual(CallSignalErrorClassifier.classify(ClientError(with: blockedError)), .blocked)

        let busyError = ErmisApiError(
            type: .otherCallInProgress,
            statusCode: 400,
            message: "other call in progress"
        )
        XCTAssertEqual(CallSignalErrorClassifier.classify(ClientError(with: busyError)), .receiverBusy)

        let bannedError = ErmisApiError(
            type: .bannedFromChannel,
            statusCode: 403,
            message: "banned"
        )
        XCTAssertEqual(CallSignalErrorClassifier.classify(ClientError(with: bannedError)), .banned)
    }

    // MARK: - 2. BlockedUsersStore & Ephemeral Group Message Collapse/Reveal State

    func testBlockedUsersStoreAndGroupMessageCollapseRevealLifecycle() {
        let store = BlockedUsersStore()
        XCTAssertTrue(store.blockedUserIds.isEmpty)
        XCTAssertFalse(store.isBlocked("bob"))

        store.replace(with: ["bob"], authoritative: true)
        XCTAssertTrue(store.isBlocked("bob"))
        XCTAssertFalse(store.isBlocked("charlie"))

        let groupCid = "team:proj-1:group-1"
        let topicCid = "topic:proj-1:topic-1"
        let dmCid = "messaging:proj-1:dm-1"

        var sessionState = BlockedMessageCollapseState()

        // Blocked sender in group & topic channels collapses by default
        XCTAssertTrue(sessionState.isCollapsed(
            cid: groupCid,
            messageId: "msg-1",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))
        XCTAssertTrue(sessionState.isCollapsed(
            cid: topicCid,
            messageId: "msg-2",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))

        // DM, system messages, non-blocked users, and self NEVER collapse
        XCTAssertFalse(sessionState.isCollapsed(
            cid: dmCid,
            messageId: "msg-dm",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))
        XCTAssertFalse(sessionState.isCollapsed(
            cid: groupCid,
            messageId: "msg-sys",
            senderId: "bob",
            typeRaw: MessageType.system.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))
        XCTAssertFalse(sessionState.isCollapsed(
            cid: groupCid,
            messageId: "msg-charlie",
            senderId: "charlie",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))

        // Inline Show -> reveals ONLY that message
        XCTAssertTrue(sessionState.toggleReveal(messageId: "msg-1"))
        XCTAssertTrue(sessionState.isRevealed(messageId: "msg-1"))
        XCTAssertFalse(sessionState.isCollapsed(
            cid: groupCid,
            messageId: "msg-1",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))
        XCTAssertTrue(sessionState.isCollapsed(
            cid: topicCid,
            messageId: "msg-2",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))

        // Inline Hide -> re-collapses
        XCTAssertFalse(sessionState.toggleReveal(messageId: "msg-1"))
        XCTAssertTrue(sessionState.isCollapsed(
            cid: groupCid,
            messageId: "msg-1",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))

        // Reopening view session (new state instance) re-collapses previously revealed message
        sessionState.reveal(messageId: "msg-1")
        XCTAssertTrue(sessionState.isRevealed(messageId: "msg-1"))
        let reopenedSessionState = BlockedMessageCollapseState()
        XCTAssertTrue(reopenedSessionState.isCollapsed(
            cid: groupCid,
            messageId: "msg-1",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))

        // Unblocking restores normal non-collapsed visibility
        store.setBlocked(false, for: "bob")
        XCTAssertFalse(store.isBlocked("bob"))
        XCTAssertFalse(reopenedSessionState.isCollapsed(
            cid: groupCid,
            messageId: "msg-1",
            senderId: "bob",
            typeRaw: MessageType.regular.rawValue,
            blockedUserIds: store.blockedUserIds,
            currentUserId: "alice"
        ))
    }

    // MARK: - 3. Stale external_commit MLS Guard

    func testStaleExternalCommitGuardIgnoresPastOrEqualEpochWithoutStuckRepair() {
        // Past epoch (< localEpoch) -> stale external_commit ignored cleanly
        XCTAssertTrue(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .externalCommit,
            localEpoch: 5,
            eventEpoch: 3,
            hasDurableProof: false,
            receiptMatches: false,
            isOwnCommit: false,
            isOperationalGroup: true
        ))

        // Equal epoch (== localEpoch) without proof/receipt/own -> stale external_commit ignored cleanly
        XCTAssertTrue(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .externalCommit,
            localEpoch: 5,
            eventEpoch: 5,
            hasDurableProof: false,
            receiptMatches: false,
            isOwnCommit: false,
            isOperationalGroup: true
        ))

        // Epoch 0 external_commit -> ignored cleanly
        XCTAssertTrue(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .externalCommit,
            localEpoch: 1,
            eventEpoch: 0,
            hasDurableProof: false,
            receiptMatches: false,
            isOwnCommit: false,
            isOperationalGroup: true
        ))

        // Next epoch (+1) -> MUST process, not ignore
        XCTAssertFalse(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .externalCommit,
            localEpoch: 5,
            eventEpoch: 6,
            hasDurableProof: false,
            receiptMatches: false,
            isOwnCommit: false,
            isOperationalGroup: true
        ))

        // Future gap (+2) -> real gap, NOT stale
        XCTAssertFalse(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .externalCommit,
            localEpoch: 5,
            eventEpoch: 7,
            hasDurableProof: false,
            receiptMatches: false,
            isOwnCommit: false,
            isOperationalGroup: true
        ))

        // Own receipt / own commit / durable proof -> MUST enter receipt finalization path, not stale ignore
        XCTAssertFalse(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .externalCommit,
            localEpoch: 5,
            eventEpoch: 5,
            hasDurableProof: false,
            receiptMatches: true,
            isOwnCommit: false,
            isOperationalGroup: true
        ))
        XCTAssertFalse(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .externalCommit,
            localEpoch: 5,
            eventEpoch: 5,
            hasDurableProof: false,
            receiptMatches: false,
            isOwnCommit: true,
            isOperationalGroup: true
        ))

        // Regular commit at equal epoch is NOT classified as stale external_commit
        XCTAssertFalse(E2eeCommitEpochAction.isStaleExternalCommit(
            protocolType: .commit,
            localEpoch: 5,
            eventEpoch: 5,
            hasDurableProof: false,
            receiptMatches: false,
            isOwnCommit: false,
            isOperationalGroup: true
        ))
    }

    // MARK: - 4. PA2 Discovery, Privacy, Invite Lookup, Direction Normalization & WS Event Parsing

    func testPa2DiscoveryEndpointsInviteCodeHelpersAndDirectionNormalization() throws {
        let getDisc: Endpoint<UserDiscoverySettingsPayload> = .getDiscoverySettings(projectId: "p1")
        XCTAssertEqual(getDisc.path.value, "uss/v1/users/me/discovery")
        XCTAssertEqual(getDisc.method, .get)
        XCTAssertEqual(getDisc.urlType, .auth)

        let putDisc: Endpoint<UserDiscoverySettingsPayload> = .updateDiscoverySettings(
            username: "alice_dev",
            discoverByEmail: false,
            discoverByPhone: true,
            rotateInviteCode: true,
            projectId: "p1"
        )
        XCTAssertEqual(putDisc.path.value, "uss/v1/users/me/discovery")
        XCTAssertEqual(putDisc.method, .put)
        XCTAssertEqual(putDisc.urlType, .auth)

        let lookupEp: Endpoint<DiscoveryUserPayload> = .lookupUserByInviteCode(code: "INV999", projectId: "p1")
        XCTAssertEqual(lookupEp.path.value, "uss/v1/users/by-invite/INV999")
        XCTAssertEqual(lookupEp.method, .get)
        XCTAssertEqual(lookupEp.urlType, .auth)

        XCTAssertEqual(ErmisClient.normalizeInviteLookupCode("invite:XYZ123"), "XYZ123")
        XCTAssertEqual(ErmisClient.normalizeInviteLookupCode("INVITE: abc "), "abc")
        XCTAssertEqual(ErmisClient.extractInviteCodeIfApplicable(from: "invite:XYZ123"), "XYZ123")
        XCTAssertEqual(ErmisClient.extractInviteCodeIfApplicable(from: "https://uhm.app/i/CODE77"), "CODE77")
        XCTAssertNil(ErmisClient.extractInviteCodeIfApplicable(from: "alice@example.com"))
        XCTAssertNil(ErmisClient.extractInviteCodeIfApplicable(from: "@alice_dev"))

        let sentReqEp: Endpoint<ListFriendRequestsPayload> = .getFriendRequests(projectId: "p1", direction: "sent")
        let sentQuery = sentReqEp.query as? [String: String]
        XCTAssertEqual(sentQuery?["direction"], "outgoing")

        let recvReqEp: Endpoint<ListFriendRequestsPayload> = .getFriendRequests(projectId: "p1", direction: "received")
        let recvQuery = recvReqEp.query as? [String: String]
        XCTAssertEqual(recvQuery?["direction"], "incoming")
    }

    func testPa2DiscoverySentGroupInvitesAndUssConflictErrorParsing() throws {
        let decoder = JSONDecoder()

        let discoveryJson = Data("""
        {"username":"alice_dev","discover_by_email":false,"discover_by_phone":true,"invite_code":"K9M2P4"}
        """.utf8)
        let discovery = try decoder.decode(UserDiscoverySettingsPayload.self, from: discoveryJson)
        XCTAssertEqual(discovery.username, "alice_dev")
        XCTAssertFalse(discovery.discoverByEmail)
        XCTAssertTrue(discovery.discoverByPhone)
        XCTAssertEqual(discovery.inviteCode, "K9M2P4")

        // Zero-PII search result (email & phone redacted as null)
        let searchJson = Data("""
        {"data":[{"id":"bob-1","project_id":"p1","name":"Bob","avatar":"https://cdn.example/b.png","username":"bob_dev","email":null,"phone":null}],"page":1,"count":1,"page_count":1,"total":1}
        """.utf8)
        let searchResult = try decoder.decode(DiscoveryUserListPayload.self, from: searchJson)
        XCTAssertEqual(searchResult.data.count, 1)
        XCTAssertEqual(searchResult.data.first?.id, "bob-1")
        XCTAssertEqual(searchResult.data.first?.username, "bob_dev")
        XCTAssertNil(searchResult.data.first?.email)
        XCTAssertNil(searchResult.data.first?.phone)

        // Bellboy SentGroupInviteItem omits `mls_enabled` — must decode safely with default `false`
        let sentInvitesJson = Data("""
        {"invites":[{"cid":"team:p1:grp1","channel_id":"p1:grp1","channel_type":"team","channel_name":"Dev Team","target_user_id":"bob-1","invited_by":"alice-1","created_at":"2026-12-18T10:00:00Z"}]}
        """.utf8)
        let sentInvites = try decoder.decode(ListSentGroupInvitesPayload.self, from: sentInvitesJson)
        XCTAssertEqual(sentInvites.invites.count, 1)
        XCTAssertEqual(sentInvites.invites.first?.channelName, "Dev Team")
        XCTAssertEqual(sentInvites.invites.first?.mlsEnabled, false)

        // USS 409 USERNAME_TAKEN preserves error code and description via DefaultRequestDecoder
        let requestDecoder = DefaultRequestDecoder()
        let conflictBody = Data("""
        {"error":"USERNAME_TAKEN","description":"Username is already taken"}
        """.utf8)
        let response = HTTPURLResponse(
            url: URL(string: "https://api.example.com/uss/v1/users/me/discovery")!,
            statusCode: 409,
            httpVersion: nil,
            headerFields: nil
        )
        XCTAssertThrowsError(
            try requestDecoder.decodeRequestResponse(
                data: conflictBody,
                response: response,
                error: nil
            ) as UserDiscoverySettingsPayload
        ) { error in
            guard let apiError = error as? ErmisApiError else {
                return XCTFail("Expected ErmisApiError, got \(error)")
            }
            XCTAssertEqual(apiError.httpStatusCode, 409)
            XCTAssertTrue(apiError.message.contains("USERNAME_TAKEN"))
            XCTAssertTrue(apiError.message.contains("already taken"))
        }
    }

    func testPa2WebSocketEventsDecodeCleanly() throws {
        let wsDecoder = JSONDecoder.default

        // Friend request with string `message` MUST decode without clashing with `MessagePayload`
        let receivedJson = Data("""
        {"type":"friend.request_received","cid":"*","request_id":"req-42","project_id":"p1","sender_id":"alice","receiver_id":"bob","status":"pending","message":"Hi Bob!","created_at":"2026-12-18T12:00:00.000Z"}
        """.utf8)
        let receivedPayload = try wsDecoder.decode(EventPayload.self, from: receivedJson)
        let receivedEvent = try receivedPayload.event() as? FriendRequestEvent
        XCTAssertEqual(receivedEvent?.eventType, .friendRequestReceived)
        XCTAssertEqual(receivedEvent?.requestId, "req-42")
        XCTAssertEqual(receivedEvent?.senderId, "alice")
        XCTAssertEqual(receivedEvent?.receiverId, "bob")
        XCTAssertEqual(receivedEvent?.message, "Hi Bob!")

        let removedJson = Data("""
        {"type":"friend.removed","cid":"*","project_id":"p1","user_id":"alice","other_id":"bob","created_at":"2026-12-18T12:05:00.000Z"}
        """.utf8)
        let removedPayload = try wsDecoder.decode(EventPayload.self, from: removedJson)
        let removedEvent = try removedPayload.event() as? FriendRemovedEvent
        XCTAssertEqual(removedEvent?.userId, "alice")
        XCTAssertEqual(removedEvent?.otherId, "bob")

        let userBlockedJson = Data("""
        {"type":"user.blocked","cid":"*","project_id":"p1","blocker_id":"alice","blocked_id":"carol","created_at":"2026-12-20T12:00:00.000Z"}
        """.utf8)
        let userBlockedPayload = try wsDecoder.decode(EventPayload.self, from: userBlockedJson)
        let userBlockedEvent = try userBlockedPayload.event() as? UserBlockEvent
        XCTAssertEqual(userBlockedEvent?.eventType, .userBlocked)
        XCTAssertEqual(userBlockedEvent?.isBlocked, true)
        XCTAssertEqual(userBlockedEvent?.blockerId, "alice")
        XCTAssertEqual(userBlockedEvent?.blockedId, "carol")

        let userUnblockedJson = Data("""
        {"type":"user.unblocked","cid":"*","project_id":"p1","blocker_id":"alice","blocked_id":"carol","created_at":"2026-12-20T12:01:00.000Z"}
        """.utf8)
        let userUnblockedPayload = try wsDecoder.decode(EventPayload.self, from: userUnblockedJson)
        let userUnblockedEvent = try userUnblockedPayload.event() as? UserBlockEvent
        XCTAssertEqual(userUnblockedEvent?.eventType, .userUnblocked)
        XCTAssertEqual(userUnblockedEvent?.isBlocked, false)
        XCTAssertEqual(userUnblockedEvent?.blockerId, "alice")
        XCTAssertEqual(userUnblockedEvent?.blockedId, "carol")

        let inviteCanceledJson = Data("""
        {"type":"notification.invite_canceled","cid":"team:p1:grp1","target_user_id":"bob","canceled_by":"alice","topic_cids":[],"created_at":"2026-12-18T12:10:00.000Z"}
        """.utf8)
        let canceledPayload = try wsDecoder.decode(EventPayload.self, from: inviteCanceledJson)
        let canceledEvent = try canceledPayload.event() as? NotificationInviteCanceledEvent
        XCTAssertEqual(canceledEvent?.cid.rawValue, "team:p1:grp1")
        XCTAssertEqual(canceledEvent?.targetUserId, "bob")
        XCTAssertEqual(canceledEvent?.canceledBy, "alice")
    }
}
