//
// Copyright 2025 Ermis Inc.
//

import CoreData
import Foundation
import UserNotifications

public class MessageNotificationContent {
    public let message: ChatMessage
    public let channel: Channel?
    public let channelName: String?
    public let parentChannelName: String?
    public let parentCid: ChannelId?
    public let isE2ee: Bool

    public init(
        message: ChatMessage,
        channel: Channel?,
        channelName: String? = nil,
        parentChannelName: String? = nil,
        parentCid: ChannelId? = nil,
        isE2ee: Bool = false
    ) {
        self.message = message
        self.channel = channel
        self.channelName = channelName
        self.parentChannelName = parentChannelName
        self.parentCid = parentCid
        self.isE2ee = isE2ee
    }
}

public class ReactionNewNotificationContent {
    public let user: ChatUser
    public let reactionType: MessageReactionType

    init(user: ChatUser, reactionType: MessageReactionType) {
        self.user = user
        self.reactionType = reactionType
    }
}

public class UnknownNotificationContent {
    public let content: UNNotificationContent

    public init(content: UNNotificationContent) {
        self.content = content
    }
}

public struct PushNotificationContent {
    public let type: PushNotificationContentType
    public var cid: ChannelId?
    public var message: ChatMessage?
    public var channel: Channel?
    public var channelName: String?
    public var parentChannelName: String?
    public var parentCid: ChannelId?
    public var isE2ee: Bool
    public var user: ChatUser?
    public var reactionType: MessageReactionType?
    public var event: Event?
    public var content: UNNotificationContent
    public var isSuppressed: Bool
    public var restrictedUntil: Date?
    public var isRestrictedPermanent: Bool

    public init(
        type: PushNotificationContentType = .addedToChannel,
        cid: ChannelId? = nil,
        message: ChatMessage? = nil,
        channel: Channel? = nil,
        channelName: String? = nil,
        parentChannelName: String? = nil,
        parentCid: ChannelId? = nil,
        isE2ee: Bool = false,
        user: ChatUser? = nil,
        reactionType: MessageReactionType? = nil,
        event: Event? = nil,
        content: UNNotificationContent,
        isSuppressed: Bool = false,
        restrictedUntil: Date? = nil,
        isRestrictedPermanent: Bool = false
    ) {
        self.type = type
        self.cid = cid
        self.message = message
        self.channel = channel
        self.channelName = channelName
        self.parentChannelName = parentChannelName
        self.parentCid = parentCid
        self.isE2ee = isE2ee
        self.user = user
        self.reactionType = reactionType
        self.event = event
        self.content = content
        self.isSuppressed = isSuppressed
        self.restrictedUntil = restrictedUntil
        self.isRestrictedPermanent = isRestrictedPermanent
    }
}

public enum PushNotificationContentType {
    case message
    case addedToChannel
    case channelDelete
    case reactionNew
    case memberPromoted
    case memberDemoted
    case memberBanned
    case memberUnBanned
    case memberRestricted
    case memberUnrestricted
    case channelE2eeEnabled
    case userAcceptInvitation
    case editMessage
    case callSignal
    case unknown
}

enum PushNotificationError: Error {
    case invalidUserInfo(String)
}

public class PushNotificationInfo {
    public let cid: ChannelId?
    public let parentCid: ChannelId?
    public let messageId: MessageId?
    public let eventType: EventType?
    public let custom: [String: String]?

    public init(content: UNNotificationContent) throws {
        guard let stringPayload = content.userInfo["data"] as? String,
              let data = stringPayload.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PushNotificationError.invalidUserInfo("missing data")
        }

        guard let type = payload["type"] as? String else {
            throw PushNotificationError.invalidUserInfo("missing type key")
        }

        eventType = EventType(rawValue: type)

        if let cid = payload["cid"] as? String {
            self.cid = try? ChannelId(cid: cid)
        } else {
            cid = nil
        }

        if let parentCid = payload["parent_cid"] as? String {
            self.parentCid = try? ChannelId(cid: parentCid)
        } else {
            parentCid = nil
        }

        if EventType.messageNew.rawValue == type,
           let id = payload["id"] as? String {
            messageId = MessageId(id)
        } else {
            messageId = nil
        }

        custom = payload.removingValues(forKeys: ["cid", "type", "id"]) as? [String: String]
    }
}

public class RemoteNotificationHandler {
    var client: ErmisClient
    var content: UNNotificationContent
    let chatCategoryIdentifiers: Set<String> = ["ermis.chat", "MESSAGE_NEW"]
    let database: DatabaseContainer
    let messageRepository: MessageRepository
    let extensionLifecycle: NotificationExtensionLifecycle
    let eventDecoder: AnyEventDecoder

    public init(client: ErmisClient, eventDecoder: AnyEventDecoder, content: UNNotificationContent) {
        self.client = client
        self.content = content
        self.eventDecoder = eventDecoder
        database = client.databaseContainer
        messageRepository = client.messageRepository
        extensionLifecycle = client.extensionLifecycle
    }

    public func handleNotification() async -> PushNotificationContent {
        await withCheckedContinuation { continuation in
            handleNotification { content in
                continuation.resume(returning: content)
            }
        }
    }

    public func handleNotification(completion: @escaping (PushNotificationContent) -> Void) -> Bool {
        getContent(completion: completion)
        return true
    }

    private func getContent(completion: @escaping (PushNotificationContent) -> Void) {
        guard let payload = content.userInfo["data"] as? String else {
            completion(PushNotificationContent(type: .unknown, content: content))
            return
        }
        getContent(from: payload, completion: completion)
    }

    private func getContent(from payload: String, completion: @escaping (PushNotificationContent) -> Void) {
        guard let jsonData = payload.data(using: .utf8) else {
            completion(PushNotificationContent(type: .unknown, content: content))
            return
        }

        let rawPayload = (try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]) ?? [:]
        let rawChannel = rawPayload["channel"] as? [String: Any]
        let payloadChannelName = ((rawPayload["channel_name"] as? String) ?? (rawChannel?["name"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadParentCidString = ((rawPayload["parent_cid"] as? String) ?? (rawChannel?["parent_cid"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadParentChannelName = ((rawPayload["parent_channel_name"] as? String) ?? (rawChannel?["parent_channel_name"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadSenderName = (rawPayload["sender_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadSenderAvatar = (rawPayload["sender_avatar"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadIsE2ee = (rawPayload["is_e2ee"] as? Bool) == true

        func resolveChannelContext(for channel: Channel?) -> (channelName: String?, parentCid: ChannelId?, parentChannelName: String?) {
            let dbChannelName = channel?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedChannelName = (dbChannelName?.isEmpty == false ? dbChannelName : nil)
                ?? (payloadChannelName?.isEmpty == false ? payloadChannelName : nil)

            let resolvedParentCid: ChannelId? = channel?.parentCid
                ?? payloadParentCidString.flatMap { $0.isEmpty ? nil : (try? ChannelId(cid: $0)) }

            var resolvedParentName = (payloadParentChannelName?.isEmpty == false ? payloadParentChannelName : nil)
            if resolvedParentName == nil, let resolvedParentCid {
                let dbParentName = self.getChannel(with: resolvedParentCid)?.name?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let dbParentName, !dbParentName.isEmpty {
                    resolvedParentName = dbParentName
                }
            }
            return (resolvedChannelName, resolvedParentCid, resolvedParentName)
        }

        // Bellboy push payloads simplify `channel` to `{cid, name, image, parent_cid}`, which can fail full
        // ChannelDetailPayload decoding for channel.created / channel.deleted. Fall back to raw JSON metadata
        // so NSE always localizes invitation/deletion notifications instead of leaving English APNs fallbacks.
        guard let event = try? eventDecoder.decode(from: jsonData) else {
            let rawType = (rawPayload["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawCidString: String? = {
                if let cid = rawPayload["cid"] as? String, !cid.isEmpty { return cid }
                if let cid = rawChannel?["cid"] as? String, !cid.isEmpty { return cid }
                if let chType = rawPayload["channel_type"] as? String,
                   let chId = rawPayload["channel_id"] as? String,
                   !chType.isEmpty, !chId.isEmpty {
                    return "\(chType):\(chId)"
                }
                return nil
            }()
            let rawCid = rawCidString.flatMap { try? ChannelId(cid: $0) }
            let dbChannel = rawCid.flatMap { self.getChannel(with: $0) }
            let channelCtx = resolveChannelContext(for: dbChannel)

            switch rawType {
            case "channel.created", "notification.invited", "notification.added_to_channel":
                completion(PushNotificationContent(type: .addedToChannel,
                                                   cid: rawCid,
                                                   channel: dbChannel,
                                                   channelName: channelCtx.channelName,
                                                   parentChannelName: channelCtx.parentChannelName,
                                                   parentCid: channelCtx.parentCid,
                                                   content: content))
            case "member.added":
                let addedUserId = (rawPayload["member"] as? [String: Any])?["user_id"] as? String
                if let currentUserId = self.client.currentUserId,
                   let addedUserId,
                   addedUserId != currentUserId {
                    completion(PushNotificationContent(type: .unknown, cid: rawCid, content: content))
                } else {
                    completion(PushNotificationContent(type: .addedToChannel,
                                                       cid: rawCid,
                                                       channel: dbChannel,
                                                       channelName: channelCtx.channelName,
                                                       parentChannelName: channelCtx.parentChannelName,
                                                       parentCid: channelCtx.parentCid,
                                                       content: content))
                }
            case "channel.deleted":
                completion(PushNotificationContent(type: .channelDelete,
                                                   cid: rawCid,
                                                   channel: dbChannel,
                                                   channelName: channelCtx.channelName,
                                                   parentChannelName: channelCtx.parentChannelName,
                                                   parentCid: channelCtx.parentCid,
                                                   content: content))
            case "channel.e2ee_enabled":
                completion(PushNotificationContent(type: .channelE2eeEnabled,
                                                   cid: rawCid,
                                                   channel: dbChannel,
                                                   channelName: channelCtx.channelName,
                                                   parentChannelName: channelCtx.parentChannelName,
                                                   parentCid: channelCtx.parentCid,
                                                   content: content))
            default:
                completion(PushNotificationContent(type: .unknown, cid: rawCid, content: content))
            }
            return
        }

        let persistToDatabase = !shouldSkipDatabasePersistence(for: event)

        // If the main app is active and connected via WebSocket, it will receive and process this
        // event through the WebSocket pipeline. Similarly, E2EE push payloads have `mls_ciphertext`
        // stripped by the server and must never be written from the NSE process into the shared
        // Core Data store (which can clobber ciphertext or detach `decryptedMessage`).
        if !persistToDatabase {
            getContent(from: event, persistToDatabase: false, completion: completion)
            return
        }

        client.eventNotificationCenter.process(event) {
            getContent(from: event, persistToDatabase: true, completion: completion)
        }

        func effectiveBlockedUserIds(for cid: ChannelId) -> Set<UserId> {
            var blocked = self.client.blockedUserIds
            let currentUserId = self.client.currentUserId
            let sharedBlocked = BlockedUserFilter.loadSharedBlockedUserIds(
                appGroupIdentifier: self.client.config.applicationGroupIdentifier,
                namespace: self.client.config.effectiveStorageNamespace,
                userId: currentUserId
            )
            blocked.formUnion(sharedBlocked)
            self.database.backgroundReadOnlyContext.performAndWait {
                let dbBlocked = BlockedUserFilter.resolveBlockedUserIdsFromDatabase(
                    in: self.database.backgroundReadOnlyContext,
                    currentUserId: currentUserId
                )
                blocked.formUnion(dbBlocked)
            }
            return blocked
        }

        func getContent(
            from event: Event,
            persistToDatabase: Bool,
            completion: @escaping (PushNotificationContent) -> Void
        ) {
            switch event {
            case let event as MessageNewEventDTO:
                let blockedIds = effectiveBlockedUserIds(for: event.cid)
                if BlockedUserFilter.shouldSuppressNotification(
                    senderId: event.message.user.id,
                    isSystemMessage: event.message.type == .system,
                    blockedUserIds: blockedIds,
                    currentUserId: self.client.currentUserId
                ) {
                    completion(PushNotificationContent(type: .unknown,
                                                       cid: event.cid,
                                                       event: event,
                                                       content: self.content,
                                                       isSuppressed: true))
                    return
                }
                let isE2ee = payloadIsE2ee || isE2eeMessageEvent(payload: event.message, cid: event.cid)
                // Get user's name first (prefers Bellboy PA4 push payload -> CoreData -> API fallback)
                getUserInfo(
                    userId: event.user.userId,
                    projectId: event.cid.projectId,
                    payloadSenderName: payloadSenderName,
                    payloadSenderAvatar: payloadSenderAvatar,
                    persistToDatabase: persistToDatabase
                ) { user in
                    if !persistToDatabase {
                        let channel = self.getChannel(with: event.cid)
                        let channelCtx = resolveChannelContext(for: channel)
                        let message = self.makeTransientMessage(
                            from: event.message,
                            cid: event.cid,
                            resolvedAuthor: user,
                            isE2ee: isE2ee
                        )
                        completion(PushNotificationContent(type: .message,
                                                           cid: event.cid,
                                                           message: message,
                                                           channel: channel,
                                                           channelName: channelCtx.channelName,
                                                           parentChannelName: channelCtx.parentChannelName,
                                                           parentCid: channelCtx.parentCid,
                                                           isE2ee: isE2ee,
                                                           user: user,
                                                           event: event,
                                                           content: self.content))
                        return
                    }
                    self.database.write { session in
                        let message = try? session.saveMessage(payload: event.message,
                                                             for: event.cid,
                                                             syncOwnReactions: false,
                                                             cache: nil).asModel()
                        let channel = try? session.channel(cid: event.cid)?.asModel()
                        let channelCtx = resolveChannelContext(for: channel)

                        if let message {
                            completion(PushNotificationContent(type: .message,
                                                               cid: event.cid,
                                                               message: message,
                                                               channel: channel,
                                                               channelName: channelCtx.channelName,
                                                               parentChannelName: channelCtx.parentChannelName,
                                                               parentCid: channelCtx.parentCid,
                                                               isE2ee: isE2ee,
                                                               user: user,
                                                               event: event,
                                                               content: self.content))
                        } else {
                            completion(PushNotificationContent(type: .unknown,
                                                               cid: event.cid,
                                                               event: event,
                                                               content: self.content))
                        }
                    }
                }
            case let event as NotificationChannelCreatedEventDTO:
                let channel = getChannel(with: event.channel.cid)
                let channelCtx = resolveChannelContext(for: channel)
                completion(.init(type: .addedToChannel,
                                 cid: event.channel.cid,
                                 channel: channel,
                                 channelName: channelCtx.channelName,
                                 parentChannelName: channelCtx.parentChannelName,
                                 parentCid: channelCtx.parentCid,
                                 event: event,
                                 content: self.content))
            case let event as NotificationInvitedEventDTO:
                let channel = getChannel(with: event.cid)
                let channelCtx = resolveChannelContext(for: channel)
                completion(.init(type: .addedToChannel,
                                 cid: event.cid,
                                 channel: channel,
                                 channelName: channelCtx.channelName,
                                 parentChannelName: channelCtx.parentChannelName,
                                 parentCid: channelCtx.parentCid,
                                 event: event,
                                 content: self.content))
            case let event as MemberAddedEventDTO:
                if let currentUserId = self.client.currentUserId, event.member.userId != currentUserId {
                    completion(PushNotificationContent(type: .unknown,
                                                       cid: event.cid,
                                                       event: event,
                                                       content: self.content))
                    return
                }
                let channel = getChannel(with: event.cid)
                let channelCtx = resolveChannelContext(for: channel)
                completion(.init(type: .addedToChannel,
                                 cid: event.cid,
                                 channel: channel,
                                 channelName: channelCtx.channelName,
                                 parentChannelName: channelCtx.parentChannelName,
                                 parentCid: channelCtx.parentCid,
                                 event: event,
                                 content: self.content))
            case let event as NotificationChannelDeletedEventDTO:
                let channel = getChannel(with: event.channel.cid)
                let channelCtx = resolveChannelContext(for: channel)

                completion(.init(type: .channelDelete,
                                 cid: event.cid,
                                 channel: channel,
                                 channelName: channelCtx.channelName,
                                 parentChannelName: channelCtx.parentChannelName,
                                 parentCid: channelCtx.parentCid,
                                 event: event,
                                 content: self.content))
            case let event as ReactionNewEventDTO:
                let blockedIds = effectiveBlockedUserIds(for: event.cid)
                if BlockedUserFilter.shouldSuppressNotification(
                    senderId: event.user.userId,
                    isSystemMessage: false,
                    blockedUserIds: blockedIds,
                    currentUserId: self.client.currentUserId
                ) {
                    completion(PushNotificationContent(type: .unknown,
                                                       cid: event.cid,
                                                       event: event,
                                                       content: self.content,
                                                       isSuppressed: true))
                    return
                }
                getUserInfo(
                    userId: event.user.userId,
                    projectId: event.cid.projectId,
                    payloadSenderName: payloadSenderName,
                    payloadSenderAvatar: payloadSenderAvatar,
                    persistToDatabase: persistToDatabase
                ) { user in
                    guard let user else {
                        completion(PushNotificationContent(type: .unknown,
                                                           cid: event.cid,
                                                           event: event,
                                                           content: self.content))
                        return
                    }
                    let reactionType = event.reaction.type
                    let channel = self.getChannel(with: event.cid)
                    let channelCtx = resolveChannelContext(for: channel)
                    completion(.init(type: .reactionNew,
                                     cid: event.cid,
                                     channel: channel,
                                     channelName: channelCtx.channelName,
                                     parentChannelName: channelCtx.parentChannelName,
                                     parentCid: channelCtx.parentCid,
                                     user: user, reactionType: reactionType,
                                     event: event,
                                     content: self.content))
                }
            case let event as MemberUpdatedEventDTO:
                let channel = getChannel(with: event.cid)
                let channelCtx = resolveChannelContext(for: channel)
                if event.payload.eventType == .memberRestricted {
                    completion(.init(type: .memberRestricted,
                                     cid: event.cid,
                                     channel: channel,
                                     channelName: channelCtx.channelName,
                                     parentChannelName: channelCtx.parentChannelName,
                                     parentCid: channelCtx.parentCid,
                                     event: event,
                                     content: content,
                                     restrictedUntil: event.member.restrictedUntil,
                                     isRestrictedPermanent: event.member.isRestrictedPermanent ?? false))
                } else if event.payload.eventType == .memberUnrestricted {
                    completion(.init(type: .memberUnrestricted,
                                     cid: event.cid,
                                     channel: channel,
                                     channelName: channelCtx.channelName,
                                     parentChannelName: channelCtx.parentChannelName,
                                     parentCid: channelCtx.parentCid,
                                     event: event,
                                     content: content))
                } else if event.member.role == .member {
                    completion(.init(type: .memberDemoted,
                                     cid: event.cid,
                                     channel: channel,
                                     event: event,
                                     content: content))
                } else if event.member.role == .moderator {
                    completion(.init(type: .memberPromoted,
                                     cid: event.cid,
                                     channel: channel,
                                     event: event,
                                     content: content))
                } else {
                    completion(.init(type: .unknown,
                                     cid: event.cid,
                                     channel: channel,
                                     event: event,
                                     content: content))
                }
            case let event as MemberBannedEventDTO:
                let channel = getChannel(with: event.cid)
                completion(.init(type: .memberBanned,
                                 cid: event.cid,
                                 channel: channel,
                                 event: event,
                                 content: content))
            case let event as MemberUnbannedEventDTO:
                let channel = getChannel(with: event.cid)
                completion(.init(type: .memberUnBanned,
                                 cid: event.cid,
                                 channel: channel,
                                 event: event,
                                 content: content))
            case let event as ChannelE2eeEnabledEventDTO:
                let channel = getChannel(with: event.cid)
                let channelCtx = resolveChannelContext(for: channel)
                completion(.init(type: .channelE2eeEnabled,
                                 cid: event.cid,
                                 channel: channel,
                                 channelName: channelCtx.channelName,
                                 parentChannelName: channelCtx.parentChannelName,
                                 parentCid: channelCtx.parentCid,
                                 event: event,
                                 content: content))
            case let event as NotificationInviteAcceptedEventDTO:
                let fallbackContent = self.content
                getUserInfo(
                    userId: event.member.userId,
                    projectId: event.cid.projectId,
                    payloadSenderName: payloadSenderName,
                    payloadSenderAvatar: payloadSenderAvatar,
                    persistToDatabase: persistToDatabase
                ) { [weak self] user in
                    guard let self else {
                        completion(PushNotificationContent(type: .unknown,
                                                           cid: event.cid,
                                                           event: event,
                                                           content: fallbackContent))
                        return
                    }
                    guard let user else {
                        completion(PushNotificationContent(type: .unknown,
                                                           cid: event.cid,
                                                           event: event,
                                                           content: self.content))
                        return
                    }
                    let channel = self.getChannel(with: event.cid)
                    completion(.init(type: .userAcceptInvitation,
                                     cid: event.cid,
                                     channel: channel,
                                     user: user,
                                     event: event,
                                     content: content))
                }
            case let event as MessageUpdatedEventDTO:
                let blockedIds = effectiveBlockedUserIds(for: event.cid)
                if BlockedUserFilter.shouldSuppressNotification(
                    senderId: event.message.user.id,
                    isSystemMessage: event.message.type == .system,
                    blockedUserIds: blockedIds,
                    currentUserId: self.client.currentUserId
                ) {
                    completion(PushNotificationContent(type: .unknown,
                                                       cid: event.cid,
                                                       event: event,
                                                       content: self.content,
                                                       isSuppressed: true))
                    return
                }
                let isE2ee = payloadIsE2ee || isE2eeMessageEvent(payload: event.message, cid: event.cid)
                // Get user's name first (prefers Bellboy PA4 push payload -> CoreData -> API fallback)
                getUserInfo(
                    userId: event.user.userId,
                    projectId: event.cid.projectId,
                    payloadSenderName: payloadSenderName,
                    payloadSenderAvatar: payloadSenderAvatar,
                    persistToDatabase: persistToDatabase
                ) { user in
                    if !persistToDatabase {
                        let channel = self.getChannel(with: event.cid)
                        let channelCtx = resolveChannelContext(for: channel)
                        let message = self.makeTransientMessage(
                            from: event.message,
                            cid: event.cid,
                            resolvedAuthor: user,
                            isE2ee: isE2ee
                        )
                        completion(.init(type: .message,
                                         cid: event.cid,
                                         message: message,
                                         channel: channel,
                                         channelName: channelCtx.channelName,
                                         parentChannelName: channelCtx.parentChannelName,
                                         parentCid: channelCtx.parentCid,
                                         isE2ee: isE2ee,
                                         user: user,
                                         event: event,
                                         content: self.content))
                        return
                    }
                    self.database.write { session in

                        guard let message = try? session.saveMessage(payload: event.message,
                                                                     for: event.cid,
                                                                     syncOwnReactions: false,
                                                                     cache: nil).asModel() else {
                            completion(PushNotificationContent(type: .unknown, event: event, content: self.content))
                            return
                        }

                        let channel = try? session.channel(cid: event.cid)?.asModel()
                        let channelCtx = resolveChannelContext(for: channel)
                        completion(.init(type: .message,
                                         cid: event.cid,
                                         message: message,
                                         channel: channel,
                                         channelName: channelCtx.channelName,
                                         parentChannelName: channelCtx.parentChannelName,
                                         parentCid: channelCtx.parentCid,
                                         isE2ee: isE2ee,
                                         user: user,
                                         event: event,
                                         content: self.content))
                    }
                }
            case let event as CallSignalEventDTO:
                let channel = self.getChannel(with: event.cid)
                completion(.init(type: .callSignal,
                                 cid: event.cid,
                                 channel: channel,
                                 event: event,
                                 content: self.content))
            default:
                completion(PushNotificationContent(type: .unknown,
                                                   event: event,
                                                   content: self.content))
            }
        }
    }

    private func shouldSkipDatabasePersistence(for event: Event) -> Bool {
        if extensionLifecycle.isAppReceivingWebSocketEvents {
            return true
        }
        switch event {
        case let event as MessageNewEventDTO:
            return isE2eeMessageEvent(payload: event.message, cid: event.cid)
        case let event as MessageUpdatedEventDTO:
            return isE2eeMessageEvent(payload: event.message, cid: event.cid)
        case is ChannelE2eeEnabledEventDTO:
            return true
        default:
            return false
        }
    }

    private func isE2eeMessageEvent(payload: MessagePayload, cid: ChannelId) -> Bool {
        if payload.mlsEpoch != nil || payload.encryptedData != nil || payload.groupGeneration > 0 || !payload.e2eeAttachmentIds.isEmpty {
            return true
        }
        return database.backgroundReadOnlyContext.performAndWait {
            ChannelDTO.load(cid: cid, context: self.database.backgroundReadOnlyContext)?.isE2eeEnabled ?? false
        }
    }

    private func makeTransientUser(from payload: UserPayload, projectId: String) -> ChatUser {
        ChatUser(
            id: payload.id,
            projectId: payload.projectId.isEmpty ? projectId : payload.projectId,
            name: payload.name,
            imageURL: payload.imageURL,
            phone: payload.phone,
            email: payload.email,
            isOnline: payload.isOnline ?? false,
            isBanned: payload.isBanned ?? false,
            isFlaggedByCurrentUser: false,
            userRole: payload.role ?? UserRole(rawValue: "user"),
            createdAt: payload.createdAt,
            updatedAt: payload.updatedAt,
            deactivatedAt: payload.deactivatedAt,
            lastActiveAt: payload.lastActiveAt,
            teams: Set(payload.teams),
            language: payload.language.map { TranslationLanguage(languageCode: $0) }
        )
    }

    private func makeTransientMessage(
        from payload: MessagePayload,
        cid: ChannelId,
        resolvedAuthor: ChatUser?,
        isE2ee: Bool
    ) -> ChatMessage {
        let author = resolvedAuthor ?? makeTransientUser(from: payload.user, projectId: cid.projectId)
        let mentionedUsers: Set<ChatUser> = isE2ee ? [] : database.backgroundReadOnlyContext.performAndWait {
            let users = payload.mentionedUsers.compactMap { userId -> ChatUser? in
                try? self.database.backgroundReadOnlyContext.user(id: userId, projectId: cid.projectId)?.asModel()
            }
            return Set(users)
        }
        let attachments: [AnyMessageAttachment] = isE2ee ? [] : payload.attachments.enumerated().compactMap { index, attachment in
            guard let data = try? JSONEncoder.default.encode(attachment.payload) else { return nil }
            return AnyMessageAttachment(
                id: AttachmentId(cid: cid, messageId: payload.id, index: index),
                type: attachment.type,
                payload: data,
                thumbnailData: nil,
                uploadingState: nil
            )
        }
        var message = ChatMessage(
            id: payload.id,
            cid: payload.cid ?? cid,
            text: isE2ee ? "" : payload.text,
            encryptedData: payload.encryptedData.map { Data($0) },
            mlsEpoch: payload.mlsEpoch,
            mlsGroupGeneration: payload.groupGeneration,
            oldTexts: nil,
            type: payload.type,
            command: payload.command,
            createdAt: payload.createdAt,
            locallyCreatedAt: nil,
            updatedAt: payload.updatedAt,
            deletedAt: payload.deletedAt,
            arguments: payload.args,
            parentMessageId: payload.parentId,
            replyCount: payload.replyCount,
            quotedMessageId: payload.quotedMessageId,
            quotedMessage: { nil },
            forwardChannelId: payload.forwardChannelId,
            isBounced: false,
            isSilent: payload.isSilent,
            isShadowed: payload.isShadowed,
            reactionScores: payload.reactionScores,
            reactionCounts: payload.reactionCounts,
            author: { author },
            mentionedUsers: { mentionedUsers },
            mentionedAll: isE2ee ? false : payload.mentionedAll,
            threadParticipants: { [] },
            threadParticipantsCount: { 0 },
            attachments: { attachments },
            latestReplies: { [] },
            localState: nil,
            isFlaggedByCurrentUser: false,
            latestReactions: { [] },
            currentUserReactions: { [] },
            currentUserReactionsCount: { 0 },
            isSentByCurrentUser: false,
            translations: nil,
            originalLanguage: nil,
            moderationDetails: nil,
            decryptedMessage: nil,
            readBy: { [] },
            readByCount: { 0 },
            underlyingContext: nil,
            textUpdatedAt: payload.messageTextUpdatedAt
        )
        if !isE2ee {
            message.stickerUrl = payload.stickerUrl
        }
        return message
    }

    private func getChannel(with cid: ChannelId) -> Channel? {
        database.backgroundReadOnlyContext.performAndWait {
            try? ChannelDTO.load(cid: cid, context: self.database.backgroundReadOnlyContext)?.asModel()
        }
    }

    private func makePayloadUser(
        userId: String,
        projectId: String,
        name: String?,
        imageURL: URL?,
        fallback: ChatUser?
    ) -> ChatUser {
        ChatUser(
            id: userId,
            projectId: projectId,
            name: name ?? fallback?.name,
            imageURL: imageURL ?? fallback?.imageURL,
            phone: fallback?.phone,
            email: fallback?.email,
            isOnline: fallback?.isOnline ?? false,
            isBanned: fallback?.isBanned ?? false,
            isFlaggedByCurrentUser: fallback?.isFlaggedByCurrentUser ?? false,
            userRole: fallback?.userRole ?? UserRole(rawValue: "user"),
            createdAt: fallback?.userCreatedAt,
            updatedAt: fallback?.userUpdatedAt,
            deactivatedAt: fallback?.userDeactivatedAt,
            lastActiveAt: fallback?.lastActiveAt,
            teams: fallback?.teams ?? [],
            language: fallback?.language
        )
    }

    private func getUserInfo(
        userId: String,
        projectId: String,
        payloadSenderName: String? = nil,
        payloadSenderAvatar: String? = nil,
        persistToDatabase: Bool = true,
        completion: @escaping (ChatUser?) -> Void
    ) {
        let resolvedPayloadName = payloadSenderName.flatMap { $0.isEmpty ? nil : $0 }
        let resolvedPayloadAvatar = payloadSenderAvatar.flatMap { $0.isEmpty ? nil : URL(string: $0) }

        let cachedUser: ChatUser? = database.backgroundReadOnlyContext.performAndWait {
            guard let user = self.database.backgroundReadOnlyContext.user(id: userId, projectId: projectId) else {
                return nil
            }
            return try? user.asModel()
        }

        // Priority 1: Bellboy PA4 server-enriched sender profile in push payload (0 ms network, immune to expired JWT).
        if let resolvedPayloadName {
            let user = makePayloadUser(
                userId: userId,
                projectId: projectId,
                name: resolvedPayloadName,
                imageURL: resolvedPayloadAvatar,
                fallback: cachedUser
            )
            completion(user)
            return
        }

        // Priority 2: Local CoreData user cache.
        if let cachedUser, !(cachedUser.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            if let resolvedPayloadAvatar, cachedUser.imageURL == nil {
                completion(makePayloadUser(
                    userId: userId,
                    projectId: projectId,
                    name: cachedUser.name,
                    imageURL: resolvedPayloadAvatar,
                    fallback: cachedUser
                ))
            } else {
                completion(cachedUser)
            }
            return
        }

        // Priority 3: Network fallback when neither push payload nor local cache has sender name.
        client.apiClient.request(endpoint: .getUserInfo(id: userId, projectId: projectId)) { result in
            switch result {
            case .success(let user):
                if !persistToDatabase {
                    let transient = self.makeTransientUser(from: user, projectId: projectId)
                    completion(transient)
                    return
                }
                self.database.write { session in
                    let userDto = try? session.saveUser(payload: user, projectId: projectId)
                    let saved = try? userDto?.asModel()
                    completion(saved)
                }
            case .failure:
                if cachedUser != nil || resolvedPayloadAvatar != nil {
                    completion(self.makePayloadUser(
                        userId: userId,
                        projectId: projectId,
                        name: cachedUser?.name,
                        imageURL: resolvedPayloadAvatar,
                        fallback: cachedUser
                    ))
                } else {
                    completion(nil)
                }
            }
        }
    }
}
