//
// Copyright 2025 Ermis Inc.
//

import Foundation
import UserNotifications
import XCTest
@testable import ErmisChat

final class NotificationExtensionLifecycleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "network.ermis.tests.extension-lifecycle.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults().removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testLegacyStickyBooleanWithoutFreshHeartbeatReturnsFalse() {
        defaults.set(true, forKey: "ermis.extension.is-receiving-events")
        let lifecycle = NotificationExtensionLifecycle(appGroupIdentifier: suiteName)
        XCTAssertFalse(lifecycle.isAppReceivingWebSocketEvents)
    }

    func testHeartbeatExpiresAfterTTLSimulatingForceQuitOrJetsam() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let lifecycle = NotificationExtensionLifecycle(appGroupIdentifier: suiteName)
        lifecycle.nowProvider = { now }

        lifecycle.setAppState(isReceivingEvents: true)
        XCTAssertTrue(lifecycle.isAppReceivingWebSocketEvents)

        // Still valid past WebSocketPingController.pingTimeInterval (25s) within 35s TTL
        now = now.addingTimeInterval(30)
        XCTAssertTrue(lifecycle.isAppReceivingWebSocketEvents)

        // Refreshing heartbeat extends validity window
        lifecycle.refreshHeartbeat()
        now = now.addingTimeInterval(20)
        XCTAssertTrue(lifecycle.isAppReceivingWebSocketEvents)

        // Past 35s without heartbeat (app force-quit/jetsam-killed) -> auto-recovers to false
        now = now.addingTimeInterval(20)
        XCTAssertFalse(lifecycle.isAppReceivingWebSocketEvents)
    }

    func testExplicitDisconnectClearsHeartbeatImmediately() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let lifecycle = NotificationExtensionLifecycle(appGroupIdentifier: suiteName)
        lifecycle.nowProvider = { now }

        lifecycle.setAppState(isReceivingEvents: true)
        XCTAssertTrue(lifecycle.isAppReceivingWebSocketEvents)

        lifecycle.setAppState(isReceivingEvents: false)
        XCTAssertFalse(lifecycle.isAppReceivingWebSocketEvents)
    }

    func testRemoteNotificationHandlerMapsSimplifiedChannelCreatedAndMemberAddedInvites() throws {
        var config = ErmisClientConfig(
            apiKeyString: "test-api-key",
            endpointEnviroment: .init(baseURL: URL(string: "https://nse-invite-fixture.invalid")!),
            isErmis: false
        )
        config.shouldInitializeMls = false
        let client = ErmisClient(config: config, token: nil, notificationTokenProvider: nil)

        // 1. Bellboy push simplifies `channel` to `{cid, name}`, which fails full ChannelDetailPayload decode.
        let groupCid = "team:project:invite-group-1"
        let channelCreatedJson = try String(
            data: JSONSerialization.data(withJSONObject: [
                "type": "channel.created",
                "cid": groupCid,
                "channel_type": "team",
                "channel_id": "project:invite-group-1",
                "channel_name": "QA Invite Group",
                "channel": [
                    "cid": groupCid,
                    "name": "QA Invite Group"
                ],
                "member": ["user_id": "invited-user"],
                "user": ["id": "inviter-user", "project_id": "project", "name": "Inviter"],
                "created_at": "2026-12-23T04:30:00.000Z"
            ]),
            encoding: .utf8
        )!
        let content1 = UNMutableNotificationContent()
        content1.userInfo = ["data": channelCreatedJson]
        let handler1 = RemoteNotificationHandler(client: client, eventDecoder: EventDecoder(), content: content1)
        let exp1 = expectation(description: "simplified channel.created mapped to .addedToChannel")
        var res1: PushNotificationContent?
        _ = handler1.handleNotification { res in
            res1 = res
            exp1.fulfill()
        }
        wait(for: [exp1], timeout: 5)
        XCTAssertEqual(res1?.type, .addedToChannel)
        XCTAssertEqual(res1?.cid?.rawValue, groupCid)
        XCTAssertEqual(res1?.channelName, "QA Invite Group")

        // 2. Bellboy `member.added` invite push to an existing group.
        let memberAddedJson = try String(
            data: JSONSerialization.data(withJSONObject: [
                "type": "member.added",
                "cid": groupCid,
                "channel_type": "team",
                "channel_id": "project:invite-group-1",
                "channel_name": "QA Invite Group",
                "topic_cids": [],
                "member": [
                    "user_id": "invited-user",
                    "channel_role": "pending",
                    "created_at": "2026-12-23T04:30:00.000Z",
                    "updated_at": "2026-12-23T04:30:00.000Z"
                ],
                "user": ["id": "inviter-user", "project_id": "project", "name": "Inviter"],
                "created_at": "2026-12-23T04:30:00.000Z"
            ]),
            encoding: .utf8
        )!
        let content2 = UNMutableNotificationContent()
        content2.userInfo = ["data": memberAddedJson]
        let handler2 = RemoteNotificationHandler(client: client, eventDecoder: EventDecoder(), content: content2)
        let exp2 = expectation(description: "member.added mapped to .addedToChannel")
        var res2: PushNotificationContent?
        _ = handler2.handleNotification { res in
            res2 = res
            exp2.fulfill()
        }
        wait(for: [exp2], timeout: 5)
        XCTAssertEqual(res2?.type, .addedToChannel)
        XCTAssertEqual(res2?.cid?.rawValue, groupCid)
        XCTAssertEqual(res2?.channelName, "QA Invite Group")

        // 3. DM invitation preserves `.messaging` cid type even when DB has no local channel row yet.
        let dmCid = "messaging:project:invite-dm-1"
        let dmCreatedJson = try String(
            data: JSONSerialization.data(withJSONObject: [
                "type": "channel.created",
                "cid": dmCid,
                "channel_type": "messaging",
                "channel_id": "project:invite-dm-1",
                "channel": ["cid": dmCid],
                "created_at": "2026-12-23T04:30:00.000Z"
            ]),
            encoding: .utf8
        )!
        let content3 = UNMutableNotificationContent()
        content3.userInfo = ["data": dmCreatedJson]
        let handler3 = RemoteNotificationHandler(client: client, eventDecoder: EventDecoder(), content: content3)
        let exp3 = expectation(description: "DM channel.created preserves messaging cid type")
        var res3: PushNotificationContent?
        _ = handler3.handleNotification { res in
            res3 = res
            exp3.fulfill()
        }
        wait(for: [exp3], timeout: 5)
        XCTAssertEqual(res3?.type, .addedToChannel)
        XCTAssertEqual(res3?.cid?.type, .messaging)
    }
}
