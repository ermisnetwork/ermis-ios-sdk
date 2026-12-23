//
// Copyright 2025 Ermis Inc.
//

import Foundation

/// Triggered when user status changes (eg. online, offline, away, etc.)
public struct UserPresenceChangedEvent: Event {
    /// The user the status changed for
    public let user: ChatUser

    /// The event timestamp
    public let createdAt: Date?
}

class UserPresenceChangedEventDTO: EventDTO {
    let user: UserPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: payload.getProjectId()) else { return nil }

        return try? UserPresenceChangedEvent(
            user: userDTO.asModel(),
            createdAt: createdAt
        )
    }
}

/// Triggered when user is updated
public struct UserUpdatedEvent: Event {
    /// The updated user
    public let user: ChatUser

    /// The event timestamp
    public let createdAt: Date?
}

class UserUpdatedEventDTO: EventDTO {
    let user: UserPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: payload.getProjectId()) else { return nil }

        return try? UserUpdatedEvent(
            user: userDTO.asModel(),
            createdAt: createdAt
        )
    }
}

/// PA4 Phase 3: Ephemeral Bellboy broadcast when a user's display name or avatar changed.
public struct UserProfileUpdatedEvent: Event {
    public let user: ChatUser
    public let version: Int64
    public let createdAt: Date?
}

class UserProfileUpdatedEventDTO: EventDTO {
    let userId: UserId
    let projectId: String
    let name: String?
    let avatar: String?
    let version: Int64
    let createdAt: Date?
    let payload: EventPayload

    init(from response: EventPayload) throws {
        userId = try response.value(at: \.userId)
        projectId = response.getProjectId()
        name = response.profileName
        avatar = response.profileAvatar
        version = response.snapshotVersion ?? 0
        createdAt = response.createdAt
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        let resolvedProjectId = projectId.isEmpty ? (session.currentUser?.users.first?.projectId ?? "") : projectId
        guard let userDTO = session.user(id: userId, projectId: resolvedProjectId) else { return nil }
        return try? UserProfileUpdatedEvent(
            user: userDTO.asModel(),
            version: version,
            createdAt: createdAt
        )
    }
}

// MARK: - User Watching

/// Triggered when a user starts/stops watching a channel
public struct UserWatchingEvent: ChannelSpecificEvent {
    /// The channel identifier a user started/stopped watching
    public let cid: ChannelId

    /// The parent channel identifier of channel a user started/stoped watching.
    public let parentCid: ChannelId?

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The event timestamp
    public let createdAt: Date

    /// The user who started/stopped watching a channel
    public let user: ChatUser

    /// The flag saying if watching was started or stopped
    public let isStarted: Bool
}

class UserWatchingEventDTO: EventDTO {
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let user: UserPayload
    let createdAt: Date
    let isStarted: Bool
    let payload: EventPayload

    init(from response: EventPayload) throws {
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        user = try response.value(at: \.user)
        createdAt = try response.value(at: \.createdAt)
        isStarted = response.eventType == .userStartWatching
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: payload.getProjectId()) else { return nil }

        return try? UserWatchingEvent(
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            createdAt: createdAt,
            user: userDTO.asModel(),
            isStarted: isStarted
        )
    }
}

// MARK: - User Ban

/// Triggered when user is banned not in a specific channel but globally.
public struct UserGloballyBannedEvent: Event {
    /// The banned user
    public let user: ChatUser

    /// The event timestamp
    public let createdAt: Date
}

struct UserGloballyBannedEventDTO: EventDTO {
    let user: UserPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: payload.getProjectId()) else { return nil }

        return try? UserGloballyBannedEvent(
            user: userDTO.asModel(),
            createdAt: createdAt
        )
    }
}

/// Triggered when user is banned in a specific channel
public struct UserBannedEvent: ChannelSpecificEvent {
    /// The channel identifer user is banned at.
    public let cid: ChannelId

    /// The parent channel identifier of channel user is banned at.
    public let parentCid: ChannelId?

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The banned user.
    public let user: ChatUser

    /// The identifier of a user who initiated a ban.
    public let ownerId: UserId

    /// The event timestamp
    public let createdAt: Date?

    /// The ban reason.
    public let reason: String?

    /// The ban expiration date.
    public let expiredAt: Date?

    /// A boolean value indicating if the ban is a shadowed ban or not.
    public let isShadowBan: Bool?
}

class UserBannedEventDTO: EventDTO {
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let user: UserPayload
//    let ownerId: UserId
    let createdAt: Date
//    let reason: String?
    let expiredAt: Date?
    let payload: EventPayload
    let isShadowBan: Bool?

    init(from response: EventPayload) throws {
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        user = try response.value(at: \.user)
//        ownerId = try response.value(at: \.createdBy?.id)
        createdAt = try response.value(at: \.createdAt)
//        reason = response.banReason
        expiredAt = nil//response.banExpiredAt
        payload = response
        isShadowBan = response.shadow
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: payload.getProjectId()) else { return nil }

        return try? UserBannedEvent(
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            user: userDTO.asModel(),
            ownerId: "ownerId",
            createdAt: createdAt,
            reason: "reason",
            expiredAt: expiredAt,
            isShadowBan: isShadowBan
        )
    }
}

/// Triggered when user is removed from global ban.
public struct UserGloballyUnbannedEvent: Event {
    /// The unbanned user.
    public let user: ChatUser

    /// The event timestamp
    public let createdAt: Date
}

struct UserGloballyUnbannedEventDTO: EventDTO {
    let user: UserPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        user = try response.value(at: \.user)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: payload.getProjectId()) else { return nil }

        return try? UserGloballyUnbannedEvent(
            user: userDTO.asModel(),
            createdAt: createdAt
        )
    }
}

/// Triggered when banned user is unbanned in a specific channel
public struct UserUnbannedEvent: ChannelSpecificEvent {
    /// The channel identifer user is unbanned at.
    public let cid: ChannelId

    /// The parent channel identifier of channel that user is unbanned at.
    public let parentCid: ChannelId?

    /// The topic cids
    public let topicCids: [ChannelId]

    /// The unbanned user.
    public let user: ChatUser

    /// The event timestamp
    public let createdAt: Date?
}

class UserUnbannedEventDTO: EventDTO {
    let cid: ChannelId
    let parentCid: ChannelId?
    let topicCids: [ChannelId]
    let user: UserPayload
    let createdAt: Date
    let payload: EventPayload

    init(from response: EventPayload) throws {
        cid = try response.value(at: \.cid)
        parentCid = try? response.value(at: \.parentCid)
        topicCids = (try? response.value(at: \.topicCids)) ?? []
        user = try response.value(at: \.user)
        createdAt = try response.value(at: \.createdAt)
        payload = response
    }

    func toDomainEvent(session: DatabaseSession) -> Event? {
        guard let userDTO = session.user(id: user.id, projectId: payload.getProjectId()) else { return nil }

        return try? UserUnbannedEvent(
            cid: cid,
            parentCid: parentCid,
            topicCids: topicCids,
            user: userDTO.asModel(),
            createdAt: createdAt
        )
    }
}
