//
// Copyright 2025 Ermis Inc.
//

import CoreData

extension NSManagedObjectContext {
    private static let localCachingKey = "network.ermis.ermisChat.local_caching_key"

    /// Provides the defaults for local caching and model serialization for this context.
    var localCachingSettings: ErmisClientConfig.LocalCaching? {
        get { userInfo[Self.localCachingKey] as? ErmisClientConfig.LocalCaching }
        set { userInfo[Self.localCachingKey] = newValue }
    }

    private static let deletedMessagesVisibilityKey = "network.ermis.ermisChat.deletedMessagesVisibility_key"

    private static let shouldShowShadowedMessagesKey = "network.ermis.ermisChat.shouldShowShadowedMessages_key"

    private static let blockedUserStoreKey = "network.ermis.ermisChat.blockedUserStore_key"

    private static let profileSnapshotVersionStoreKey = "network.ermis.ermisChat.profileSnapshotVersionStore_key"

    /// Provides the info about deleted messages behavior
    var deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility? {
        get { userInfo[Self.deletedMessagesVisibilityKey] as? ErmisClientConfig.DeletedMessageVisibility }
        set { userInfo[Self.deletedMessagesVisibilityKey] = newValue }
    }

    /// Provides the info about shadowed messages behavior
    var shouldShowShadowedMessages: Bool? {
        get { userInfo[Self.shouldShowShadowedMessagesKey] as? Bool }
        set { userInfo[Self.shouldShowShadowedMessagesKey] = newValue }
    }

    /// Shared thread-safe store of blocked user IDs for this database container.
    var blockedUserStore: BlockedUserStore? {
        get { userInfo[Self.blockedUserStoreKey] as? BlockedUserStore }
        set { userInfo[Self.blockedUserStoreKey] = newValue }
    }

    /// Current snapshot of user IDs blocked by the authenticated user.
    var blockedUserIds: Set<UserId> {
        blockedUserStore?.blockedUserIds ?? []
    }

    /// Thread-safe monotonic version store for PA4 Phase 2 & 3 profile snapshots.
    var profileSnapshotVersionStore: ProfileSnapshotVersionStore? {
        get { userInfo[Self.profileSnapshotVersionStoreKey] as? ProfileSnapshotVersionStore }
        set { userInfo[Self.profileSnapshotVersionStoreKey] = newValue }
    }
}

/// Thread-safe per-session monotonic version guard for PA4 `UserProfileSnapshotPayload` updates.
final class ProfileSnapshotVersionStore {
    private let lock = NSLock()
    private var versions: [String: Int64] = [:]

    func shouldAccept(userId: String, projectId: String, version: Int64) -> Bool {
        let key = "\(projectId)::\(userId)"
        lock.lock()
        defer { lock.unlock() }
        if let prev = versions[key] {
            if version > 0 && prev > 0 && version < prev {
                return false
            }
            if version == 0 && prev > 0 {
                return false
            }
            if version >= prev {
                versions[key] = version
            }
        } else if version > 0 {
            versions[key] = version
        }
        return true
    }

    func recordLocalUpdate(
        userId: String,
        projectId: String,
        version: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = "\(projectId)::\(trimmed)"
        lock.lock()
        defer { lock.unlock() }
        let prev = versions[key] ?? 0
        versions[key] = max(version, prev + 1)
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        versions.removeAll()
    }
}
