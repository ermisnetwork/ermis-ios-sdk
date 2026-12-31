//
// Copyright 2025 Ermis Inc.
//

import Foundation

/// An event type.
public struct EventType: RawRepresentable, Codable, Hashable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.init(rawValue: value)
    }
}

public extension EventType {
    static let healthCheck: Self = "health.check"

    // MARK: User Events

    /// When a user presence changed, e.g. online, offline, away.
    static let userPresenceChanged: Self = "user.presence.changed"
    /// When a user was updated.
    static let userUpdated: Self = "user.updated"
    /// PA4 Phase 3: Ephemeral Bellboy broadcast when a user's display name or avatar changed.
    static let userProfileUpdated: Self = "user.profile.updated"
    /// When a user starts watching a channel.
    static let userStartWatching: Self = "user.watching.start"
    /// When a user stops watching a channel.
    static let userStopWatching: Self = "user.watching.stop"
    /// Sent when a user starts typing.
    static let userStartTyping: Self = "typing.start"
    /// Sent when a user stops typing.
    static let userStopTyping: Self = "typing.stop"
    /// When a user was banned.
    static let userBanned: Self = "user.banned"
    /// When a user was unbanned.
    static let userUnbanned: Self = "user.unbanned"

    // MARK: Channel Events
    /// When a channel was updated.
    static let channelUpdated: Self = "channel.updated"
    /// Push-only event type when E2EE was enabled on a channel or gated topic.
    static let channelE2eeEnabled: Self = "channel.e2ee_enabled"
    /// When a channel was deleted.
    static let channelDeleted: Self = "channel.deleted"
    /// When a channel was hidden.
    static let channelHidden: Self = "channel.hidden"
    /// When a channel is visible.
    static let channelVisible: Self = "channel.visible"
    /// When a direct channel messages was deleted for me.
    static let directChannelDeletedForMe: Self = "chat_dm.deleted_for_me"
    /// When a direct channel messages was deleted.
    static let directChannelDeleted: Self = "chat_dm.deleted_for_everyone"
    /// When a channel was truncated.
    static let channelTruncated: Self = "channel.truncate"
    /// When a channel was pinned
    static let channelPinned: Self = "channel.pinned"
    /// When a channel was unpinned
    static let channelUnpinned: Self = "channel.unpinned"
    /// When a channel topic was enable.
    static let channelTopicEnable: Self = "channel.topic.enabled"
    /// When a channel topic was disable.
    static let channelTopicDisable: Self = "channel.topic.disabled"
    /// When a channel topic was created.
    static let channelTopicCreated: Self = "channel.topic.created"
    /// When a channel topic was updated (`B04`).
    static let channelTopicUpdated: Self = "channel.topic.updated"
    /// When a channel topic was closed.
    static let channelTopicClosed: Self = "channel.topic.closed"
    /// When a channel topic was reopened.
    static let channelTopicReopen: Self = "channel.topic.reopen"
    /// When a channel receive mls protocol message.
    static let mlsProtocol: Self = "protocol"
    static let giPublicationRequested: Self = "group_info.publish_requested"
    static let groupInfoRefreshRequested: Self = "group_info.refresh_requested"
    static let groupInfoUploaded: Self = "group_info.uploaded"
    static let keyPackagesLow: Self = "key_packages.low"
    static let keyPackagesEmpty: Self = "key_packages.empty"
    static let keyPackagesExpiring: Self = "key_packages.expiring"

    // MARK: Message Events

    /// When a new message was added on a channel.
    static let messageNew: Self = "message.new"
    /// When a message was updated.
    static let messageUpdated: Self = "message.updated"
    /// When a message was pinned.
    static let messagePinned: Self = "message.pinned"
    /// When a message was unpinned.
    static let messageUnpinned: Self = "message.unpinned"
    /// When a message was deleted.
    static let messageDeleted: Self = "message.deleted"
    /// When a message was deleted for only current user.
    static let messageDeletedForMe: Self = "message.deleted_for_me"
    /// When a channel was marked as read.
    static let messageRead: Self = "message.read"

    /// When a member was added to a channel.
    static let memberAdded: Self = "member.added"
    /// When a member joinned a public channel.
    static let memberJoinned: Self = "member.joined"
    /// When a member was updated.
    static let memberUpdated: Self = "member.updated"
    /// When a member was removed from a channel.
    static let memberRemoved: Self = "member.removed"
    /// When a member was promoted to mod.
    static let memberPromoted: Self = "member.promoted"
    /// When a member was demote to member.
    static let memberDemoted: Self = "member.demoted"
    /// When a member was banned.
    static let memberBanned: Self = "member.banned"
    /// When a member was unbanned.
    static let memberUnBanned: Self = "member.unbanned"
    /// Push-only event type when a member was muted by channel admin (`restricted_until`).
    static let memberRestricted: Self = "member.restricted"
    /// Push-only event type when a member was unmuted by channel admin.
    static let memberUnrestricted: Self = "member.unrestricted"
    /// When a member was blocked.
    static let memberBlocked: Self = "member.blocked"
    /// When a member was unblock.
    static let memberUnblocked: Self = "member.unblocked"
    // MARK: Reactions

    /// When a message reaction was added.
    static let reactionNew: Self = "reaction.new"
    /// When a message reaction updated.
    static let reactionUpdated: Self = "reaction.updated"
    /// When a message reaction deleted.
    static let reactionDeleted: Self = "reaction.deleted"

    /// When a message was added to a channel (when clients that are not currently watching the channel).
    static let notificationMessageNew: Self = "notification.message_new"
    /// When the total count of unread messages (across all channels the user is a member) changes
    /// (when clients from the user affected by the change).
    static let notificationMarkRead: Self = "notification.mark_read"

    /// When a message of a channel is marked as unread
    static let notificationMarkUnread: Self = "notification.mark_unread"

    /// When the user mutes someone.
    static let notificationMutesUpdated: Self = "notification.mutes_updated"
    /// When someone else from channel has muted someone.
    static let notificationChannelMutesUpdated: Self = "notification.channel_mutes_updated"

    /// When user create a channel.
    static let notificationChannelCreated: Self = "channel.created"

    /// When a user is invited to a channel
    static let notificationInvited: Self = "notification.invited"

    /// When a user accepted a channel invitation
    static let notificationInviteAccepted: Self = "notification.invite_accepted"

    /// When a user rejected a channel invitation
    static let notificationInviteRejected: Self = "notification.invite_rejected"

    static let notificationInviteSkipped: Self = "notification.invite_messaging_skipped"

    /// When a user rejected a direct invitation
    static let notificationInviteMessagingRejected: Self = "notification.invite_messaging_rejected"

    /// When a pending group invitation was canceled by owner/moderator
    static let notificationInviteCanceled: Self = "notification.invite_canceled"

    /// PA2 Social Graph realtime events
    static let friendRequestReceived: Self = "friend.request_received"
    static let friendRequestCreated: Self = "friend.request_created"
    static let friendRequestSent: Self = "friend.request_sent"
    static let friendRequestAccepted: Self = "friend.request_accepted"
    static let friendRequestDeclined: Self = "friend.request_declined"
    static let friendRequestCanceled: Self = "friend.request_canceled"
    static let friendRemoved: Self = "friend.removed"
    static let userBlocked: Self = "user.blocked"
    static let userUnblocked: Self = "user.unblocked"

    var isFriendRequestEvent: Bool {
        switch self {
        case .friendRequestReceived,
             .friendRequestCreated,
             .friendRequestSent,
             .friendRequestAccepted,
             .friendRequestDeclined,
             .friendRequestCanceled:
            return true
        default:
            return false
        }
    }

    /// When a user was removed from a channel.
    static let notificationRemovedFromChannel: Self = "notification.removed_from_channel"

    /// When a channel was deleted
    static let notificationChannelDeleted: Self = "notification.channel_deleted"

    /// When receive call signal
    static let callSignal: Self = "signal"
    // MARK: - Call

}

extension EventType {
    func event(from response: EventPayload) throws -> Event {
        switch self {
        case .healthCheck: return try HealthCheckEvent(from: response)

        case .userPresenceChanged: return try UserPresenceChangedEventDTO(from: response)
        case .userUpdated: return try UserUpdatedEventDTO(from: response)
        case .userProfileUpdated: return try UserProfileUpdatedEventDTO(from: response)
        case .userStartWatching, .userStopWatching: return try UserWatchingEventDTO(from: response)
        case .userStartTyping, .userStopTyping: return try TypingEventDTO(from: response)
        case .userBanned:
            return try (try? UserBannedEventDTO(from: response)) ?? UserGloballyBannedEventDTO(from: response)
        case .userUnbanned:
            return try (try? UserUnbannedEventDTO(from: response)) ?? UserGloballyUnbannedEventDTO(from: response)

        case .channelUpdated: return try ChannelUpdatedEventDTO(from: response)
        case .channelE2eeEnabled: return try ChannelE2eeEnabledEventDTO(from: response)
        case .channelDeleted: return try ChannelDeletedEventDTO(from: response)
        case .channelHidden: return try ChannelHiddenEventDTO(from: response)
        case .directChannelDeletedForMe: return try ChannelTruncatedEventDTO(from: response)
        case .directChannelDeleted: return try ChannelTruncatedEventDTO(from: response)
        case .channelTruncated: return try ChannelTruncatedEventDTO(from: response)
        case .channelVisible: return try ChannelVisibleEventDTO(from: response)
        case .channelPinned: return try ChannelPinnedEventDTO(from: response)
        case .channelUnpinned: return try ChannelUnpinnedEventDTO(from: response)
        case .channelTopicEnable: return try ChannelTopicEnableEventDTO(from: response)
        case .channelTopicDisable: return try ChannelTopicDisableEventDTO(from: response)
        case .channelTopicCreated: return try ChannelTopicCreatedEventDTO(from: response)
        case .channelTopicUpdated: return try ChannelTopicUpdatedEventDTO(from: response)
        case .channelTopicClosed: return try ChannelTopicClosedEventDTO(from: response)
        case .channelTopicReopen: return try ChannelTopicReopenedEventDTO(from: response)
        case .mlsProtocol: return try MLSEventDTO(from: response)
        case .giPublicationRequested: return try GiPublicationRequestedEventDTO(from: response)
        case .groupInfoRefreshRequested: return try GroupInfoRefreshRequestedEventDTO(from: response)
        case .groupInfoUploaded: return try GroupInfoUploadedEventDTO(from: response)
        case .keyPackagesLow, .keyPackagesEmpty, .keyPackagesExpiring:
            return try KeyPackageRefillEventDTO(from: response)

        case .messageNew: return try MessageNewEventDTO(from: response)
        case .messageUpdated, "pollchoice.new", "pollchoice.delete", "pollchoices.updated":
            return try MessageUpdatedEventDTO(from: response)
        case .messagePinned: return try MessagePinnedEventDTO(from: response)
        case .messageUnpinned: return try MessagePinnedEventDTO(from: response)
        case .messageDeleted: return try MessageDeletedEventDTO(from: response)
        case .messageDeletedForMe: return try MessageDeletedForMeEventDTO(from: response)
        case .messageRead: return try MessageReadEventDTO(from: response)

        case .memberAdded: return try MemberAddedEventDTO(from: response)
        case .memberJoinned: return try MemberJoinnedEventDTO(from: response)
        case .memberUpdated: return try MemberUpdatedEventDTO(from: response)
        case .memberRemoved: return try MemberRemovedEventDTO(from: response)
        case .memberPromoted: return try MemberUpdatedEventDTO(from: response)
        case .memberDemoted: return try MemberUpdatedEventDTO(from: response)
        case .memberBanned: return try MemberBannedEventDTO(from: response)
        case .memberUnBanned: return try MemberUnbannedEventDTO(from: response)
        case .memberRestricted: return try MemberUpdatedEventDTO(from: response)
        case .memberUnrestricted: return try MemberUpdatedEventDTO(from: response)
        case .memberBlocked: return try MemberUpdatedEventDTO(from: response)
        case .memberUnblocked: return try MemberUpdatedEventDTO(from: response)

        case .reactionNew: return try ReactionNewEventDTO(from: response)
        case .reactionUpdated: return try ReactionUpdatedEventDTO(from: response)
        case .reactionDeleted: return try ReactionDeletedEventDTO(from: response)

        case .notificationMessageNew: return try NotificationMessageNewEventDTO(from: response)

        case .notificationMarkRead:
            return response.channel == nil
                ? try NotificationMarkAllReadEventDTO(from: response)
                : try NotificationMarkReadEventDTO(from: response)
        case .notificationMarkUnread:
            return try NotificationMarkUnreadEventDTO(from: response)

        case .notificationMutesUpdated: return try NotificationMutesUpdatedEventDTO(from: response)
        case .notificationChannelCreated: return try NotificationChannelCreatedEventDTO(from: response)
        case .notificationRemovedFromChannel: return try NotificationRemovedFromChannelEventDTO(from: response)
        case .notificationChannelMutesUpdated: return try NotificationChannelMutesUpdatedEventDTO(from: response)
        case .notificationInvited:
            return try NotificationInvitedEventDTO(from: response)
        case .notificationInviteAccepted:
            return try NotificationInviteAcceptedEventDTO (from: response)
        case .notificationInviteSkipped:
            return try NotificationInviteSkippedEventDTO(from: response)
        case .notificationInviteRejected:
            return try NotificationInviteRejectedEventDTO(from: response)
        case .notificationInviteMessagingRejected:
            return try NotificationInviteMessagingRejectedEventDTO(from: response)
        case .notificationInviteCanceled:
            return try NotificationInviteCanceledEvent(from: response)
        case .friendRequestReceived,
             .friendRequestCreated,
             .friendRequestSent,
             .friendRequestAccepted,
             .friendRequestDeclined,
             .friendRequestCanceled:
            return try FriendRequestEvent(from: response)
        case .friendRemoved:
            return try FriendRemovedEvent(from: response)
        case .userBlocked,
             .userUnblocked:
            return try UserBlockEvent(from: response)
        case .notificationChannelDeleted: return try NotificationChannelDeletedEventDTO(from: response)
        case .callSignal: return try CallSignalEventDTO(from: response)
        default:
            if response.cid == nil {
                throw ClientError.UnknownUserEvent(response.eventType)
            } else {
                throw ClientError.UnknownChannelEvent(response.eventType)
            }
        }
    }
}

extension ClientError {
    class UnknownChannelEvent: ClientError {
        init(_ type: EventType) {
            super.init("Event with \(type) cannot be decoded as system event.")
        }
    }

    class UnknownUserEvent: ClientError {
        init(_ type: EventType) {
            super.init("Event with \(type) cannot be decoded as system event.")
        }
    }
}
