//
// Copyright 2026 Ermis Inc.
//

import Foundation

public extension Notification.Name {
    /// Posted when incoming or outgoing friend requests change via REST action or WebSocket event.
    static let ermisFriendRequestsDidChange = Notification.Name("network.ermis.ermisChat.friendRequestsDidChange")
    /// Posted when the user's friend list changes via accept/auto-accept/unfriend/block or WebSocket event.
    static let ermisFriendsDidChange = Notification.Name("network.ermis.ermisChat.friendsDidChange")
    /// Posted when pending/sent group invitations change via cancel/re-invite/removal or WebSocket event.
    static let ermisGroupInvitesDidChange = Notification.Name("network.ermis.ermisChat.groupInvitesDidChange")
    /// PA4 Phase 2 & 3: Posted when cached user display names or avatars change via snapshot or WS update.
    static let ermisUserProfilesDidUpdate = Notification.Name("network.ermis.ermisChat.userProfilesDidUpdate")
}

/// Realtime WebSocket event for PA2 friend request lifecycle updates
/// (`friend.request_received`, `friend.request_created`, `friend.request_sent`,
/// `friend.request_accepted`, `friend.request_declined`, `friend.request_canceled`).
public struct FriendRequestEvent: Event, Equatable {
    public let eventType: EventType
    public let requestId: String
    public let projectId: String
    public let senderId: UserId
    public let receiverId: UserId
    public let status: String
    public let message: String?
    public let createdAt: Date

    init(from response: EventPayload) throws {
        self.eventType = response.eventType
        self.requestId = try response.value(at: \.requestId)
        self.projectId = response.projectId
        self.senderId = try response.value(at: \.senderId)
        self.receiverId = try response.value(at: \.receiverId)
        self.status = response.status ?? ""
        self.message = response.friendRequestMessage
        self.createdAt = response.createdAt ?? Date()
    }
}

/// Realtime WebSocket event emitted to both sides when a friendship is removed (`friend.removed`).
public struct FriendRemovedEvent: Event, Equatable {
    public let projectId: String
    public let userId: UserId
    public let otherId: UserId
    public let createdAt: Date

    init(from response: EventPayload) throws {
        self.projectId = response.projectId
        self.userId = try response.value(at: \.userId)
        self.otherId = try response.value(at: \.otherId)
        self.createdAt = response.createdAt ?? Date()
    }
}

/// Multi-device self-sync WebSocket event emitted ONLY to the blocker's own sessions
/// when a user is globally blocked (`user.blocked`) or unblocked (`user.unblocked`).
public struct UserBlockEvent: Event, Equatable {
    public let eventType: EventType
    public let projectId: String
    public let blockerId: UserId
    public let blockedId: UserId
    public let createdAt: Date

    public var isBlocked: Bool {
        eventType == .userBlocked
    }

    init(from response: EventPayload) throws {
        self.eventType = response.eventType
        self.projectId = response.projectId
        self.blockerId = try response.value(at: \.blockerId)
        self.blockedId = try response.value(at: \.blockedId)
        self.createdAt = response.createdAt ?? Date()
    }
}

/// Realtime WebSocket event emitted when a pending group invitation is canceled (`notification.invite_canceled`).
public struct NotificationInviteCanceledEvent: ChannelSpecificEvent, Equatable {
    public let cid: ChannelId
    public let parentCid: ChannelId?
    public let topicCids: [ChannelId]
    public let targetUserId: UserId
    public let canceledBy: UserId
    public let createdAt: Date

    init(from response: EventPayload) throws {
        self.cid = try response.value(at: \.cid)
        self.parentCid = response.parentCid
        self.topicCids = response.topicCids ?? []
        self.targetUserId = try response.value(at: \.targetUserId)
        self.canceledBy = response.canceledBy ?? ""
        self.createdAt = response.createdAt ?? Date()
    }
}
