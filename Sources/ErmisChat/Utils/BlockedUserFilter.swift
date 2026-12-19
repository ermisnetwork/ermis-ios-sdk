//
// Copyright 2025 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation

public extension Notification.Name {
    /// Posted when the current user's blocked user ID set changes (block/unblock, contacts sync, logout).
    static let ermisBlockedUsersDidChange = Notification.Name("network.ermis.ermisChat.blockedUsersDidChange")
}

/// Public alias exposing the thread-safe blocked users store.
public typealias BlockedUsersStore = BlockedUserStore

/// Thread-safe holder of user IDs blocked by the active user (direction-aware),
/// with optional shared App Group UserDefaults snapshot persistence for extensions (NSE).
public final class BlockedUserStore {
    private struct PersistenceConfig {
        let userDefaults: UserDefaults
        let key: String
    }

    private let lock = NSLock()
    private var storage: Set<UserId> = []
    private var hasAuthoritativeSync = false
    private var persistence: PersistenceConfig?

    public init() {}

    public var blockedUserIds: Set<UserId> {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    public func isBlocked(_ userId: String?) -> Bool {
        guard let userId, !userId.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return storage.contains(userId)
    }

    /// Configures shared App Group snapshot persistence for the given `(namespace, userId)` scope
    /// and seeds the in-memory store from any existing snapshot if no authoritative sync has completed yet.
    /// Returns `true` if the in-memory blocked set changed.
    @discardableResult
    func configurePersistence(
        appGroupIdentifier: String?,
        namespace: String?,
        userId: String?,
        userDefaults overrideDefaults: UserDefaults? = nil
    ) -> Bool {
        let resolvedConfig: PersistenceConfig?
        if let userId, !userId.isEmpty,
           let defaults = overrideDefaults ?? BlockedUserFilter.sharedUserDefaults(appGroupIdentifier: appGroupIdentifier) {
            let key = BlockedUserFilter.sharedSnapshotKey(namespace: namespace, userId: userId)
            resolvedConfig = PersistenceConfig(userDefaults: defaults, key: key)
        } else {
            resolvedConfig = nil
        }

        lock.lock()
        defer { lock.unlock() }
        persistence = resolvedConfig
        guard !hasAuthoritativeSync,
              let resolvedConfig,
              let persisted = resolvedConfig.userDefaults.stringArray(forKey: resolvedConfig.key) else {
            return false
        }
        let persistedSet = Set(persisted.filter { !$0.isEmpty })
        let merged = storage.union(persistedSet)
        guard merged != storage else { return false }
        storage = merged
        return true
    }

    /// Replaces the blocked set. When `authoritative == true` (e.g., `/v1/blocks` or `/contacts/list` response),
    /// subsequent non-authoritative Core Data seeds are ignored until `clear()`.
    @discardableResult
    public func replace(with ids: Set<UserId>, authoritative: Bool = true) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if authoritative {
            hasAuthoritativeSync = true
        }
        let changed = storage != ids
        storage = ids
        persistLocked()
        return changed
    }

    /// Merges locally discovered blocked IDs (e.g., cold-start Core Data DM rows) ONLY before
    /// an authoritative server `/contacts/list` sync has completed.
    @discardableResult
    func mergeSeedIfNotAuthoritative(_ ids: Set<UserId>) -> Bool {
        guard !ids.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard !hasAuthoritativeSync else { return false }
        let merged = storage.union(ids)
        guard merged != storage else { return false }
        storage = merged
        persistLocked()
        return true
    }

    @discardableResult
    public func setBlocked(_ blocked: Bool, for userId: UserId) -> Bool {
        guard !userId.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        let updated: Set<UserId>
        if blocked {
            updated = storage.union([userId])
        } else {
            updated = storage.subtracting([userId])
        }
        guard updated != storage else { return false }
        storage = updated
        persistLocked()
        return true
    }

    @discardableResult
    public func clear(clearPersistedSnapshot: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        hasAuthoritativeSync = false
        if clearPersistedSnapshot, let persistence {
            persistence.userDefaults.removeObject(forKey: persistence.key)
        }
        let changed = !storage.isEmpty
        storage = []
        return changed
    }

    private func persistLocked() {
        guard let persistence else { return }
        persistence.userDefaults.set(Array(storage).sorted(), forKey: persistence.key)
    }
}

/// Ephemeral per-view-session collapse/reveal state for blocked users' messages in non-DM channels.
///
/// Reopening or recreating the message list starts with an empty `revealedMessageIds` set so
/// previously revealed blocked messages automatically re-collapse.
public struct BlockedMessageCollapseState: Equatable {
    public private(set) var revealedMessageIds: Set<MessageId> = []

    public init() {}

    public func isBlockedGroupMessage(
        cid: String,
        senderId: String?,
        typeRaw: String?,
        blockedUserIds: Set<String>,
        currentUserId: String?
    ) -> Bool {
        BlockedUserFilter.isHiddenBlockedGroupMessage(
            cid: cid,
            senderId: senderId,
            typeRaw: typeRaw,
            blockedUserIds: blockedUserIds,
            currentUserId: currentUserId
        )
    }

    public func isRevealed(messageId: MessageId) -> Bool {
        revealedMessageIds.contains(messageId)
    }

    public func isCollapsed(
        cid: String,
        messageId: MessageId,
        senderId: String?,
        typeRaw: String?,
        blockedUserIds: Set<String>,
        currentUserId: String?
    ) -> Bool {
        guard isBlockedGroupMessage(
            cid: cid,
            senderId: senderId,
            typeRaw: typeRaw,
            blockedUserIds: blockedUserIds,
            currentUserId: currentUserId
        ) else {
            return false
        }
        return !revealedMessageIds.contains(messageId)
    }

    @discardableResult
    public mutating func toggleReveal(messageId: MessageId) -> Bool {
        if revealedMessageIds.contains(messageId) {
            revealedMessageIds.remove(messageId)
            return false
        } else {
            revealedMessageIds.insert(messageId)
            return true
        }
    }

    public mutating func reveal(messageId: MessageId) {
        revealedMessageIds.insert(messageId)
    }

    public mutating func hide(messageId: MessageId) {
        revealedMessageIds.remove(messageId)
    }

    public mutating func reset() {
        revealedMessageIds.removeAll()
    }
}

/// Pure display/preview/unread/notification filter for blocked users in group/topic channels (uhm-023).
///
/// MLS protocol invariant: NEVER use this helper to drop MLS commits, proposals, welcomes,
/// decrypts, or Core Data message persistence. Blocking filters presentation and notifications
/// only so group ratchets remain healthy and unblocking immediately restores visibility.
public enum BlockedUserFilter {
    /// UserInfo key tagged on notifications suppressed by `NotificationService` so foreground
    /// `UNUserNotificationCenterDelegate.willPresent` suppresses banners/badges/sounds cleanly.
    public static let suppressedNotificationUserInfoKey = "network.ermis.ermisChat.suppressedBlockedNotification"

    public static func isGroupChannelCid(_ cid: String) -> Bool {
        guard !cid.isEmpty else { return false }
        return !cid.hasPrefix("\(ChannelType.messaging.rawValue):")
    }

    /// Extract user IDs that `currentUserId` has blocked from `/contacts/list`.
    /// Enforces directionality: only rows where `contact.userId == currentUserId` and
    /// `contact.relationStatus == .blocked` count as users blocked by the current user.
    public static func extractBlockedUserIds(
        from contacts: [FriendContactPayload],
        currentUserId: String?
    ) -> Set<UserId> {
        guard let currentUserId, !currentUserId.isEmpty else { return [] }
        var result: Set<UserId> = []
        for contact in contacts where contact.relationStatus == .blocked {
            guard contact.userId == currentUserId,
                  !contact.otherId.isEmpty,
                  contact.otherId != currentUserId else {
                continue
            }
            result.insert(contact.otherId)
        }
        return result
    }

    public static func isHiddenBlockedGroupMessage(
        cid: String,
        senderId: String?,
        typeRaw: String?,
        blockedUserIds: Set<String>,
        currentUserId: String?
    ) -> Bool {
        guard isGroupChannelCid(cid), !blockedUserIds.isEmpty else { return false }
        if typeRaw == MessageType.system.rawValue { return false }
        guard let senderId, !senderId.isEmpty, senderId != currentUserId else { return false }
        return blockedUserIds.contains(senderId)
    }

    static func blockedUsersPredicate(
        for cid: String,
        blockedUserIds: Set<String>,
        currentUserId: String?
    ) -> NSPredicate? {
        guard isGroupChannelCid(cid) else { return nil }
        var effective = blockedUserIds
        if let currentUserId {
            effective.remove(currentUserId)
        }
        guard !effective.isEmpty else { return nil }
        let projectId = (try? ChannelId(cid: cid))?.projectId ?? ""
        var storageIds = Set<String>()
        for uid in effective {
            storageIds.insert(uid)
            if !projectId.isEmpty {
                storageIds.insert(uid + projectId)
            }
        }
        return NSPredicate(
            format: "type == %@ OR NOT (user.id IN %@)",
            MessageType.system.rawValue,
            Array(storageIds)
        )
    }

    static func blockedUsersSearchPredicate(
        blockedUserIds: Set<String>,
        currentUserId: String?,
        projectId: String? = nil
    ) -> NSPredicate? {
        var effective = blockedUserIds
        if let currentUserId {
            effective.remove(currentUserId)
        }
        guard !effective.isEmpty else { return nil }
        let resolvedProjectId = projectId ?? ""
        var storageIds = Set<String>()
        for uid in effective {
            storageIds.insert(uid)
            if !resolvedProjectId.isEmpty {
                storageIds.insert(uid + resolvedProjectId)
            }
        }
        return NSPredicate(
            format: "channel.typeRawValue == %@ OR type == %@ OR NOT (user.id IN %@)",
            ChannelType.messaging.rawValue,
            MessageType.system.rawValue,
            Array(storageIds)
        )
    }

    /// Computes effective unread count excluding hidden blocked group messages while preventing
    /// double-subtraction when live WS messages were already skipped by `ChannelReadUpdaterMiddleware`.
    static func adjustUnreadCount(
        cid: String,
        rawUnread: Int,
        lastReadAt: Date?,
        messages: Set<MessageDTO>,
        blockedUserIds: Set<String>,
        currentUserId: String?
    ) -> Int {
        guard rawUnread > 0, isGroupChannelCid(cid), !blockedUserIds.isEmpty else {
            return rawUnread
        }
        var blockedUnreadCount = 0
        var visibleUnreadCount = 0
        for message in messages {
            guard message.deletedAt == nil, !message.isHardDeleted else { continue }
            guard !message.isSilent, message.parentMessageId == nil else { continue }
            guard message.type != MessageType.system.rawValue else { continue }
            if let lastReadAt, message.createdAt.bridgeDate <= lastReadAt {
                continue
            }
            if message.user.userId == currentUserId {
                continue
            }
            if isHiddenBlockedGroupMessage(
                cid: cid,
                senderId: message.user.userId,
                typeRaw: message.type,
                blockedUserIds: blockedUserIds,
                currentUserId: currentUserId
            ) {
                blockedUnreadCount += 1
            } else {
                visibleUnreadCount += 1
            }
        }
        return min(rawUnread, max(visibleUnreadCount, rawUnread - blockedUnreadCount))
    }

    public static func shouldSuppressNotification(
        senderId: String?,
        isSystemMessage: Bool,
        blockedUserIds: Set<String>,
        currentUserId: String?
    ) -> Bool {
        guard !isSystemMessage, let senderId, !senderId.isEmpty, senderId != currentUserId else {
            return false
        }
        return blockedUserIds.contains(senderId)
    }

    /// Resolves the shared App Group `UserDefaults` suite if configured.
    public static func sharedUserDefaults(appGroupIdentifier: String?) -> UserDefaults? {
        guard let appGroupIdentifier, !appGroupIdentifier.isEmpty else { return nil }
        return UserDefaults(suiteName: appGroupIdentifier)
    }

    /// Scoped snapshot key isolating QA namespaces and authenticated accounts inside shared App Group defaults.
    public static func sharedSnapshotKey(namespace: String?, userId: String) -> String {
        let normalizedNamespace = namespace ?? ""
        let scopeHash = SHA256.hash(data: Data(normalizedNamespace.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        return "network.ermis.ermisChat.blockedUsers.v1.\(scopeHash).\(userId)"
    }

    /// Reads the persisted blocked-user snapshot written by the main app into shared App Group defaults.
    /// Safe to call from Notification Service Extension (NSE) before any network call.
    public static func loadSharedBlockedUserIds(
        appGroupIdentifier: String?,
        namespace: String?,
        userId: String?,
        userDefaults overrideDefaults: UserDefaults? = nil
    ) -> Set<UserId> {
        guard let userId, !userId.isEmpty,
              let defaults = overrideDefaults ?? sharedUserDefaults(appGroupIdentifier: appGroupIdentifier) else {
            return []
        }
        let key = sharedSnapshotKey(namespace: namespace, userId: userId)
        guard let raw = defaults.stringArray(forKey: key) else { return [] }
        return Set(raw.filter { !$0.isEmpty })
    }

    /// Writes the blocked-user snapshot to shared App Group defaults.
    public static func saveSharedBlockedUserIds(
        _ ids: Set<UserId>,
        appGroupIdentifier: String?,
        namespace: String?,
        userId: String?,
        userDefaults overrideDefaults: UserDefaults? = nil
    ) {
        guard let userId, !userId.isEmpty,
              let defaults = overrideDefaults ?? sharedUserDefaults(appGroupIdentifier: appGroupIdentifier) else {
            return
        }
        let key = sharedSnapshotKey(namespace: namespace, userId: userId)
        defaults.set(Array(ids).sorted(), forKey: key)
    }

    /// Reads blocked DM peers directly from Core Data (`type == "messaging"` and `membership.isBlocked == YES`).
    /// Safe to call from main app cold start or Notification Service Extension.
    static func resolveBlockedUserIdsFromDatabase(
        in context: NSManagedObjectContext,
        currentUserId: String?
    ) -> Set<UserId> {
        guard let currentUserId, !currentUserId.isEmpty else { return [] }
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.predicate = NSPredicate(
            format: "typeRawValue == %@ AND membership.isBlocked == YES",
            ChannelType.messaging.rawValue
        )
        guard let channels = try? context.fetch(request) else { return [] }
        var blocked: Set<UserId> = []
        for channel in channels {
            if let peer = channel.members.first(where: { $0.user.userId != currentUserId && !$0.user.userId.isEmpty }) {
                blocked.insert(peer.user.userId)
            }
        }
        return blocked
    }
}
