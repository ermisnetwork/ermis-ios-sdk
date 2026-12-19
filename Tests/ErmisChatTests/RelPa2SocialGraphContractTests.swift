//
// Copyright 2026 Ermis Inc.
//

import XCTest
@testable import ErmisChat

final class RelPa2SocialGraphContractTests: XCTestCase {

    func testPa2EventTypesMatchBellboyWireContract() {
        XCTAssertEqual(EventType.friendRequestReceived.rawValue, "friend.request_received")
        XCTAssertEqual(EventType.friendRequestSent.rawValue, "friend.request_sent")
        XCTAssertEqual(EventType.friendRequestAccepted.rawValue, "friend.request_accepted")
        XCTAssertEqual(EventType.friendRequestDeclined.rawValue, "friend.request_declined")
        XCTAssertEqual(EventType.friendRequestCanceled.rawValue, "friend.request_canceled")
        XCTAssertEqual(EventType.friendRemoved.rawValue, "friend.removed")
        XCTAssertEqual(EventType.notificationInviteCanceled.rawValue, "notification.invite_canceled")
    }

    func testPa2EndpointsUseExpectedPathsAndMethods() throws {
        let friendsEp: Endpoint<ListFriendsPayload> = .getFriends(projectId: "p1")
        XCTAssertEqual(friendsEp.path.value, "v1/friends")
        XCTAssertEqual(friendsEp.method, .get)

        let sendReqEp: Endpoint<SendFriendRequestPayload> = .sendFriendRequest(targetUserId: "bob", message: "Hi")
        XCTAssertEqual(sendReqEp.path.value, "v1/friends/requests")
        XCTAssertEqual(sendReqEp.method, .post)

        let acceptEp: Endpoint<FriendRequestActionPayload> = .acceptFriendRequest(requestId: "req-1")
        XCTAssertEqual(acceptEp.path.value, "v1/friends/requests/req-1/accept")

        let declineEp: Endpoint<FriendRequestActionPayload> = .declineFriendRequest(requestId: "req-1")
        XCTAssertEqual(declineEp.path.value, "v1/friends/requests/req-1/decline")

        let cancelReqEp: Endpoint<FriendRequestActionPayload> = .cancelFriendRequest(requestId: "req-1")
        XCTAssertEqual(cancelReqEp.path.value, "v1/friends/requests/req-1")
        XCTAssertEqual(cancelReqEp.method, .delete)

        let unfriendEp: Endpoint<UnfriendPayload> = .unfriend(userId: "bob")
        XCTAssertEqual(unfriendEp.path.value, "v1/friends/bob")
        XCTAssertEqual(unfriendEp.method, .delete)

        let blocksEp: Endpoint<ListBlocksPayload> = .getBlockedUsers()
        XCTAssertEqual(blocksEp.path.value, "v1/blocks")

        let blockEp: Endpoint<BlockActionPayload> = .blockUserGlobal(userId: "bob")
        XCTAssertEqual(blockEp.path.value, "v1/blocks/bob")
        XCTAssertEqual(blockEp.method, .post)

        let unblockEp: Endpoint<BlockActionPayload> = .unblockUserGlobal(userId: "bob")
        XCTAssertEqual(unblockEp.method, .delete)

        let getPrivEp: Endpoint<UserPrivacySettingsPayload> = .getPrivacySettings()
        XCTAssertEqual(getPrivEp.path.value, "v1/users/me/privacy")

        let putPrivEp: Endpoint<UserPrivacySettingsPayload> = .updatePrivacySettings(messagePrivacy: "contacts_only")
        XCTAssertEqual(putPrivEp.method, .put)

        let sentInvEp: Endpoint<ListSentGroupInvitesPayload> = .getSentGroupInvites()
        XCTAssertEqual(sentInvEp.path.value, "v1/invites/sent")

        let cid = try ChannelId(cid: "team:p1:grp")
        let cancelEndpoint: Endpoint<CancelGroupInvitePayload> = .cancelGroupInvite(cid: cid, targetUserId: "bob")
        XCTAssertEqual(cancelEndpoint.path.value, "invites/team/p1:grp/cancel")
        XCTAssertEqual(cancelEndpoint.method, .post)
    }

    func testPa2PayloadsDecodeBellboyJson() throws {
        let decoder = JSONDecoder()

        let friendsJson = Data("""
        {"friends":[{"user_id":"bob","since":"2026-12-18T00:00:00Z","online":true}],"next_cursor":"123|bob","total":1}
        """.utf8)
        let friends = try decoder.decode(ListFriendsPayload.self, from: friendsJson)
        XCTAssertEqual(friends.total, 1)
        XCTAssertEqual(friends.friends.first?.userId, "bob")
        XCTAssertEqual(friends.friends.first?.online, true)

        let reqJson = Data("""
        {"outcome":"created","request":{"id":"req-1","project_id":"p1","sender_id":"alice","receiver_id":"bob","status":"pending","message":"Hi!","created_at":"2026-12-18T00:00:00Z","updated_at":"2026-12-18T00:00:00Z"}}
        """.utf8)
        let sent = try decoder.decode(SendFriendRequestPayload.self, from: reqJson)
        XCTAssertEqual(sent.outcome, "created")
        XCTAssertEqual(sent.request?.message, "Hi!")

        let blocksJson = Data("""
        {"blocks":[{"blocker_id":"alice","blocked_id":"bob","created_at":"2026-12-18T00:00:00Z"}]}
        """.utf8)
        let blocks = try decoder.decode(ListBlocksPayload.self, from: blocksJson)
        XCTAssertEqual(blocks.blocks.first?.blockedId, "bob")

        let privacyJson = Data("""
        {"call_privacy":"contacts_only","message_privacy":"contacts_only"}
        """.utf8)
        let privacy = try decoder.decode(UserPrivacySettingsPayload.self, from: privacyJson)
        XCTAssertEqual(privacy.messagePrivacy, "contacts_only")
        XCTAssertEqual(privacy.callPrivacy, "contacts_only")

        let cancelJson = Data("""
        {"canceled":true,"cid":"team:p1:grp","target_user_id":"bob"}
        """.utf8)
        let cancel = try decoder.decode(CancelGroupInvitePayload.self, from: cancelJson)
        XCTAssertTrue(cancel.canceled)
        XCTAssertEqual(cancel.targetUserId, "bob")
    }
}
