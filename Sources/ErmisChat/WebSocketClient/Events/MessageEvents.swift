//
// Copyright 2025 Ermis Inc.
//

import Foundation

/// Triggered when a new message is sent to channel.
public struct MessageNewEvent: ChannelSpecificEvent, HasUnreadCount {
    /// The user who sent a message.
    public let user: ChatUser

    /// The message that was sent.
    public let message: ChatMessage

    /// The channel identifier the message was sent to.
    public var cid: ChannelId { channel.cid }

    /// The parent channel identifier of the channel that the message was sent to.
    public var parentCid: ChannelId? { channel.parentCid }

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The channel a message was sent to.
    public let channel: Channel

    /// The event timestamp.
    public let createdAt: Date

    /// The # of channel watchers.
    public let watcherCount: Int?

    /// The unread counts.
    public let unreadCount: UnreadCount?

    /// Server-assigned monotonic per-channel message sequence (`msg_seq`), when present.
    let canonicalMessageSequence: UInt64?
}

class MessageNewEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let message: MessagePayload
    let createdAt: Date
    let watcherCount: Int?
    let unreadCount: UnreadCount?
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        message = try response.value(at: \.message)
        createdAt = try response.value(at: \.createdAt)
        watcherCount = try? response.value(at: \.watcherCount)
        unreadCount = try? response.value(at: \.unreadCount)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let messageDTO = session.message(id: message.id),
            let channelDTO = session.channel(cid: cid)
        else { return nil }

        return try? MessageNewEvent(
            user: userDTO.asModel(),
            message: messageDTO.asModel(),
            topicCids: topicCids,
            channel: channelDTO.asModel(),
            createdAt: createdAt,
            watcherCount: watcherCount,
            unreadCount: unreadCount,
            canonicalMessageSequence: message.canonicalMessageSequence
        )
    }
}

/// Triggered when a message is updated.
public struct MessageUpdatedEvent: ChannelSpecificEvent {
    /// The use who updated the message.
    public let user: ChatUser

    /// The channel identifier the message is sent to.
    public var cid: ChannelId { channel.cid }

    /// The parent channel identifier of the channel that the message is sent to.
    public var parentCid: ChannelId? { channel.parentCid }

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The channel a message is sent to.
    public let channel: Channel

    /// The updated message.
    public let message: ChatMessage

    /// The event timestamp.
    public let createdAt: Date
}

class MessageUpdatedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let message: MessagePayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        message = try response.value(at: \.message)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let messageDTO = session.message(id: message.id),
            let channelDTO = session.channel(cid: cid)
        else { return nil }

        return try? MessageUpdatedEvent(
            user: userDTO.asModel(),
            topicCids: topicCids,
            channel: channelDTO.asModel(),
            message: messageDTO.asModel(),
            createdAt: createdAt
        )
    }
}

/// Triggered when a message is updated.
public struct MessagePinnedEvent: ChannelSpecificEvent {
    /// The use who updated the message.
    public let user: ChatUser

    /// The channel identifier the message is sent to.
    public var cid: ChannelId { channel.cid }

    /// The parent channel identifier of channel that the message is sent to.
    public var parentCid: ChannelId? { channel.cid }

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The channel a message is sent to.
    public let channel: Channel

    /// The updated message.
    public let message: ChatMessage

    /// The message is pinned or unpin.
    public let isPinned: Bool

    /// The event timestamp.
    public let createdAt: Date
}

class MessagePinnedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let message: MessagePayload
    let createdAt: Date
    let payload: EventPayload
    let isPinned: Bool

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        message = try response.value(at: \.message)
        createdAt = try response.value(at: \.createdAt)
        payload = response
        isPinned = response.eventType == "message_pinned"
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let messageDTO = session.message(id: message.id),
            let channelDTO = session.channel(cid: cid)
        else { return nil }

        return try? MessagePinnedEvent(
            user: userDTO.asModel(),
            topicCids: topicCids,
            channel: channelDTO.asModel(),
            message: messageDTO.asModel(),
            isPinned: isPinned,
            createdAt: createdAt
        )
    }
}

/// Triggered when a new message is deleted.
public struct MessageDeletedEvent: ChannelSpecificEvent {
    /// The user who deleted the message.
    public let user: ChatUser?

    /// The channel identifier a message was deleted from.
    public var cid: ChannelId { channel.cid }

    /// The parent channel identifer of channel that a message was deleted from.
    public var parentCid: ChannelId? { channel.parentCid }

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The channel a message was deleted from.
    public let channel: Channel

    /// The deleted message.
    public let message: ChatMessage

    /// The event timestamp.
    public let createdAt: Date

    /// A Boolean value indicating whether it is an hard delete or not.
    public let isHardDelete: Bool
}

class MessageDeletedEventDTO: EventDTO {
    let user: UserPayload?
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let message: MessagePayload
    let createdAt: Date
    let payload: EventPayload
    let hardDelete: Bool

    init(from response: EventPayload) throws {
        user = try? response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        message = try response.value(at: \.message)
        createdAt = try response.value(at: \.createdAt)
        payload = response
        hardDelete = true//response.hardDelete
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let messageDTO = session.message(id: message.id),
            let channelDTO = session.channel(cid: cid),
            let userDTO = user.flatMap({ session.user(id: $0.id, projectId: cid.projectId) })
        else { return nil }

        return try? MessageDeletedEvent(
            user: userDTO.asModel(),
            topicCids: topicCids,
            channel: channelDTO.asModel(),
            message: messageDTO.asModel(),
            createdAt: createdAt,
            isHardDelete: hardDelete
        )
    }
}

class MessageDeletedForMeEventDTO: EventDTO {
    let user: UserPayload?
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let message: MessagePayload
    let createdAt: Date
    let payload: EventPayload
    let hardDelete: Bool

    init(from response: EventPayload) throws {
        user = try? response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        message = try response.value(at: \.message)
        createdAt = try response.value(at: \.createdAt)
        payload = response
        hardDelete = true
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let messageDTO = session.message(id: message.id),
            let channelDTO = session.channel(cid: cid),
            let userDTO = user.flatMap({ session.user(id: $0.id, projectId: cid.projectId) })
        else { return nil }

        return try? MessageDeletedEvent(
            user: userDTO.asModel(),
            topicCids: topicCids,
            channel: channelDTO.asModel(),
            message: messageDTO.asModel(),
            createdAt: createdAt,
            isHardDelete: hardDelete
        )
    }
}

/// `ChannelReadEvent`, this event tells that User has mark read all messages in channel.
public typealias ChannelReadEvent = MessageReadEvent

/// `ChannelReadEvent`, this event tells that User has mark read all messages in channel.
public struct MessageReadEvent: ChannelSpecificEvent {
    /// The user who read the channel.
    public let user: ChatUser

    /// The identifier of the read channel.
    public var cid: ChannelId { channel.cid }

    /// The parent channel identifier of  the read channel.
    public var parentCid: ChannelId? { channel.parentCid }

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The read channel.
    public let channel: Channel

    /// The event timestamp.
    public let createdAt: Date

    /// The unread counts of the current user.
    public let unreadCount: UnreadCount?
}

class MessageReadEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let createdAt: Date
    let unreadCount: UnreadCount?
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        createdAt = try response.value(at: \.createdAt)
        unreadCount = try? response.value(at: \.unreadCount)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let channelDTO = session.channel(cid: cid)
        else { return nil }

        return try? MessageReadEvent(
            user: userDTO.asModel(),
            topicCids: topicCids,
            channel: channelDTO.asModel(),
            createdAt: createdAt,
            unreadCount: unreadCount
        )
    }
}

// Triggered when the current user creates a new message and is pending to be sent.
public struct NewMessagePendingEvent: Event {
    public var message: ChatMessage
}

// Triggered when a message failed being sent.
public struct NewMessageErrorEvent: Event {
    public let messageId: MessageId
    public let error: Error
}
