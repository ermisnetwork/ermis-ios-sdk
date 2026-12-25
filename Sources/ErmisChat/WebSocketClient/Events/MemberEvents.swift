//
// Copyright 2025 Ermis Inc.
//

import Foundation

/// Triggered when a new member is added to a channel.
public struct MemberAddedEvent: MemberEvent, ChannelSpecificEvent {
    public let memberId: UserId
    /// The user who added a member to a channel.
    public let user: ChatUser

    /// The channel identifier a member was added to.
    public let cid: ChannelId

    /// The parent channel identifier a member was added to.
    public let parentCid: ChannelId?
    
    /// The topic cids
    public let topicCids: [ChannelId]

    /// The memeber that was added to a channel.
    public let member: ChannelMember?

    public let mlsEnable: Bool

    /// The event timestamp.
    public let createdAt: Date
}

class MemberAddedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    /// The topic cids
    let topicCids: [ChannelId]
    let member: MemberPayload
    let mlsEnable: Bool
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        member = try response.value(at: \.memberContainer?.member)
        mlsEnable = (try? response.mlsEnabled) ?? false
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId)
        else { return nil }
        let memberDTO = session.member(userId: member.userId, cid: cid)

        return try? MemberAddedEvent(
            memberId: member.userId,
            user: userDTO.asModel(),
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            member: memberDTO?.asModel(),
            mlsEnable: mlsEnable,
            createdAt: createdAt
        )
    }
}

/// Triggered when a new member is joinned to a channel.
public struct MemberJoinnedEvent: MemberEvent, ChannelSpecificEvent {
    /// The user who join a channel.
    public let user: ChatUser

    /// The channel identifier a member was added to.
    public let cid: ChannelId

    /// The parent channel identifier a member was added to.
    public let parentCid: ChannelId?
    
    /// The topic cids
    public let topicCids: [ChannelId]
    
    /// The memeber that was joinned to a channel.
    public let member: ChannelMember

    /// The event timestamp.
    public let createdAt: Date
}

class MemberJoinnedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let member: MemberPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.cid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        member = try response.value(at: \.memberContainer?.member)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let memberDTO = session.member(userId: member.userId, cid: cid)
        else { return nil }

        return try? MemberJoinnedEvent(
            user: userDTO.asModel(),
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            member: memberDTO.asModel(),
            createdAt: createdAt
        )
    }
}

/// Triggered when a channel member is updated.
public struct MemberUpdatedEvent: MemberEvent, ChannelSpecificEvent {
    /// The user who updated a member.
    public let user: ChatUser

    /// The channel identifier a member was updated in.
    public let cid: ChannelId

    /// The parent channel identifier a member was updated in.
    public let parentCid: ChannelId?
    
    /// The topic cids
    public let topicCids: [ChannelId]

    /// The updated member.
    public let member: ChannelMember

    /// The event timestamp.
    public let createdAt: Date

    /// Concrete event type (`member.updated`, `member.banned`, `member.unbanned`, etc.).
    public let eventType: EventType

    /// Whether the channel is MLS-enabled (populated on ban/unban events).
    public let mlsEnabled: Bool?

    /// Whether the ban already committed an atomic inline MLS eviction.
    public let mlsEvicted: Bool?

    public init(
        user: ChatUser,
        cid: ChannelId,
        parentCid: ChannelId?,
        topicCids: [ChannelId],
        member: ChannelMember,
        createdAt: Date,
        eventType: EventType = .memberUpdated,
        mlsEnabled: Bool? = nil,
        mlsEvicted: Bool? = nil
    ) {
        self.user = user
        self.cid = cid
        self.parentCid = parentCid
        self.topicCids = topicCids
        self.member = member
        self.createdAt = createdAt
        self.eventType = eventType
        self.mlsEnabled = mlsEnabled
        self.mlsEvicted = mlsEvicted
    }
}

/// Triggle when a member update.
class MemberUpdatedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let member: MemberPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        member = try response.value(at: \.memberContainer?.member)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let memberDTO = session.member(userId: member.userId, cid: cid)
        else { return nil }

        return try? MemberUpdatedEvent(
            user: userDTO.asModel(),
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            member: memberDTO.asModel(),
            createdAt: createdAt,
            eventType: payload.eventType,
            mlsEnabled: payload.mlsEnabled,
            mlsEvicted: payload.mlsEvicted
        )
    }
}

/// Triggle when a member update.
class MemberBannedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    /// The topic cids
    let topicCids: [ChannelId]
    let member: MemberPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        member = try response.value(at: \.memberContainer?.member)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let memberDTO = session.member(userId: member.userId, cid: cid)
        else { return nil }

        return try? MemberUpdatedEvent(
            user: userDTO.asModel(),
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            member: memberDTO.asModel(),
            createdAt: createdAt,
            eventType: .memberBanned,
            mlsEnabled: payload.mlsEnabled,
            mlsEvicted: payload.mlsEvicted
        )
    }
}

/// Triggle when a member update.
class MemberUnbannedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    /// The topic cids
    let topicCids: [ChannelId]
    let member: MemberPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        member = try response.value(at: \.memberContainer?.member)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard
            let userDTO = session.user(id: user.id, projectId: cid.projectId),
            let memberDTO = session.member(userId: member.userId, cid: cid)
        else { return nil }

        return try? MemberUpdatedEvent(
            user: userDTO.asModel(),
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            member: memberDTO.asModel(),
            createdAt: createdAt,
            eventType: .memberUnBanned,
            mlsEnabled: payload.mlsEnabled,
            mlsEvicted: payload.mlsEvicted
        )
    }
}

/// Triggered when a member is removed from a channel.
public struct MemberRemovedEvent: MemberEvent, ChannelSpecificEvent {
    /// The user who stopped being a member.
    public let member: ChatUser
    
    public let isSelfLeave: Bool

    /// The channel identifier a member was removed from.
    public let cid: ChannelId

    /// The parent channel identifier a member was removed from.
    public let parentCid: ChannelId?
    
    /// The topic cids
    public let topicCids: [ChannelId]

    /// The event timestamp.
    public let createdAt: Date
}

class MemberRemovedEventDTO: EventDTO {
    let member: MemberPayload
    let selfRemove: Bool
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        member = try response.value(at: \.memberContainer?.member)
        selfRemove = try response.value(at: \.selfRemove)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let memberDTO = session.member(userId: member.userId, cid: cid) else { return nil }

        return try? MemberRemovedEvent(
            member: memberDTO.asModel(),
            isSelfLeave: selfRemove,
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            createdAt: createdAt
        )
    }
}

/// Triggered when a member is promoted in a channel.
public struct MemberPromotedEvent: MemberEvent, ChannelSpecificEvent {
    public var memberUserId: UserId {
        return user.id
    }

    /// The user who stopped being a member.
    public let user: ChatUser

    /// The channel identifier a member was removed from.
    public let cid: ChannelId

    /// The parent channel identifier a member was removed from.
    public let parentCid: ChannelId?
    
    /// The topic cids
    public let topicCids: [ChannelId]

    /// The event timestamp.
    public let createdAt: Date
}

class MemberPromotedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: cid.projectId) else { return nil }

        return try? MemberPromotedEvent(
            user: userDTO.asModel(),
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            createdAt: createdAt
        )
    }
}

/// Triggered when a member is demoted in a channel.
public struct MemberDemotedEvent: MemberEvent, ChannelSpecificEvent {
    public var memberUserId: UserId {
        return user.id
    }

    /// The user who stopped being a member.
    public let user: ChatUser

    /// The channel identifier a member was removed from.
    public let cid: ChannelId

    /// The parent channel identifier a member was removed from.
    public let parentCid: ChannelId?
    
    /// The topic cids
    public let topicCids: [ChannelId]

    /// The event timestamp.
    public let createdAt: Date
}

class MemberDemotedEventDTO: EventDTO {
    let user: UserPayload
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: cid.projectId) else { return nil }

        return try? MemberDemotedEvent(
            user: userDTO.asModel(),
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            createdAt: createdAt
        )
    }
}
