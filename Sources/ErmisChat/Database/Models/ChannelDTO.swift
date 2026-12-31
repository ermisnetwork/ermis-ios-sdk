//
// Copyright 2025 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import ErmisShared

@objc(ChannelDTO)
class ChannelDTO: NSManagedObject {
    @NSManaged var cid: String
    @NSManaged var parentcid: String?
    @NSManaged var name: String?
    @NSManaged var cDescription: String?
    @NSManaged var imageURL: URL?
    @NSManaged var saveMessage: Bool
    @NSManaged var typeRawValue: String
    @NSManaged var config: ChannelConfigDTO?
    @NSManaged var ownCapabilities: [String]?
    @NSManaged var memberCapabilities: [String]?
    @NSManaged var filterWords: [String]?
    @NSManaged var createdAt: DBDate
    @NSManaged var deletedAt: DBDate?
    @NSManaged var defaultSortingAt: DBDate
    @NSManaged var updatedAt: DBDate
    @NSManaged var lastMessageAt: DBDate?

    // The oldest message of the channel we have locally coming from a regular channel query.
    // This property only lives locally, and it is useful to filter out older pinned/quoted messages
    // that do not belong to the regular channel query.
    @NSManaged var oldestMessageAt: DBDate?

    // Used for paginating newer messages while jumping to a mid-page.
    // We want to avoid new messages being inserted in the UI if we are in a mid-page.
    @NSManaged var newestMessageAt: DBDate?

    // This field is also used to implement the `clearHistory` option when hiding the channel.
    @NSManaged var truncatedAt: DBDate?

    @NSManaged var isHidden: Bool
    @NSManaged var isPublic: Bool
    @NSManaged var isPinned: Bool
    @NSManaged var watcherCount: Int64
    @NSManaged var memberCount: Int64

    @NSManaged var cooldownDuration: Int
    @NSManaged var team: String?

    // MARK: - Queries

    // The channel list queries the channel is a part of
    @NSManaged var queries: Set<ChannelListQueryDTO>

    // MARK: - Relationships

    @NSManaged var createdBy: UserDTO?
    @NSManaged var members: Set<MemberDTO>

    /// If the current user is a member of the channel, this is their MemberDTO
    @NSManaged var membership: MemberDTO?
    @NSManaged var currentlyTypingUsers: Set<UserDTO>
    @NSManaged var messages: Set<MessageDTO>
    @NSManaged var pinnedMessages: Set<MessageDTO>
    @NSManaged var reads: Set<ChannelReadDTO>
    @NSManaged var watchers: Set<UserDTO>
    @NSManaged var memberListQueries: Set<ChannelMemberListQueryDTO>
    @NSManaged var previewMessage: MessageDTO?
    @NSManaged var composerUnsentContent: ComposerContentDTO?
    @NSManaged var isClosedTopic: Bool
    @NSManaged var topicsEnabled: Bool
    @NSManaged var parent: ChannelDTO?
    @NSManaged var topics: Set<ChannelDTO>?

    // E2e
    @NSManaged var mlsEnabled: Bool
    @NSManaged var mlsEnabledAt: DBDate?
    @NSManaged var mlsEpoch: Int
    @NSManaged var e2eeGroupId: String?
    @NSManaged var e2eeInviteJoinModeRaw: String?
    @NSManaged var mlsGroupGeneration: NSNumber?
    @NSManaged var gate: NSNumber?
    /// The `created_at` of the last successfully processed E2EE sync event for this channel.
    /// Used as a cursor for POST /v1/e2ee/sync. Falls back to `mlsGroupJoinedAt` when nil.
    @NSManaged var e2eSyncCursor: DBDate?
    /// The timestamp when *this device* joined the MLS group for the channel
    /// (via external join or welcome message). Used as the fallback cursor for E2E sync
    /// when `e2eSyncCursor` is nil, so only events after the device joined are fetched.
    @NSManaged var mlsGroupJoinedAt: DBDate?
    /// The first MLS epoch this installation can decrypt for this effective group.
    /// It is persisted only from a verified Welcome or external-join proof.
    @NSManaged var mlsFirstDecryptableEpoch: NSNumber?
    /// Exact durable external-commit boundary for this installation. Events before this
    /// envelope are retained as encrypted history and must never be offered to OpenMLS.
    @NSManaged var mlsFirstDecryptableCursorCreatedAt: DBDate?
    @NSManaged var mlsFirstDecryptableCursorEventId: String?

    var e2eeInviteJoinMode: E2eeInviteJoinMode? {
        get { e2eeInviteJoinModeRaw.flatMap(E2eeInviteJoinMode.init(rawValue:)) }
        set { e2eeInviteJoinModeRaw = newValue?.rawValue }
    }

    var projectId: String? {
        guard let channelId = try? ChannelId(cid: cid) else {
            return nil
        }
        return channelId.projectId
    }

    override func willSave() {
        super.willSave()

        guard !isDeleted else {
            return
        }

        // Change to the `truncatedAt` value have effect on messages, we need to mark them dirty manually
        // to triggers related FRC updates
        if changedValues().keys.contains("truncatedAt") {
            messages
                .filter { !$0.hasChanges }
                .forEach {
                    // Simulate an update
                    $0.willChangeValue(for: \.id)
                    $0.didChangeValue(for: \.id)
                }

            // When truncating the channel, we need to reset the newestMessageAt so that
            // the channel can render newer messages in the UI.
            if newestMessageAt != nil {
                newestMessageAt = nil
            }
        }

        updateDefaultSortingAt()

        if let parent, !parent.isDeleted {
            // A topic preview edit can leave the date unchanged. Invalidate the parent too,
            // so its topic preview and timestamp are mapped again by the list observer.
            if !parent.hasChanges {
                parent.willChangeValue(for: \.cid)
                parent.didChangeValue(for: \.cid)
            }
        }
    }

    func updateDefaultSortingAt() {
        let ownMessageAt = lastMessageAt ?? previewMessage?.createdAt
        let topicMessageAt = topics?
            .filter { !$0.isDeleted && $0.deletedAt == nil }
            .compactMap { $0.lastMessageAt ?? $0.previewMessage?.createdAt }
            .max { $0.compare($1.bridgeDate) == .orderedAscending }
        let latestMessageAt = [ownMessageAt, topicMessageAt]
            .compactMap { $0 }
            .max { $0.compare($1.bridgeDate) == .orderedAscending }
        let sortingAt = latestMessageAt ?? createdAt
        if defaultSortingAt != sortingAt {
            defaultSortingAt = sortingAt
        }
    }

    /// The fetch request that returns all existed channels from the database
    static var allChannelsFetchRequest: NSFetchRequest<ChannelDTO> {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \ChannelDTO.updatedAt, ascending: false)]
        return request
    }

    static func fetchRequest(for cid: ChannelId) -> NSFetchRequest<ChannelDTO> {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \ChannelDTO.updatedAt, ascending: false)]
        request.predicate = NSPredicate(format: "cid == %@", cid.rawValue)
        return request
    }
    
    static func fetchTopicRequest(for parentCid: ChannelId) -> NSFetchRequest<ChannelDTO> {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \ChannelDTO.parentcid, ascending: true),
            NSSortDescriptor(keyPath: \ChannelDTO.isPinned, ascending: false),
            NSSortDescriptor(keyPath: \ChannelDTO.updatedAt, ascending: false),
            NSSortDescriptor(keyPath: \ChannelDTO.lastMessageAt, ascending: false),
        ]
        let matchParentId = NSPredicate(format: "parentcid == %@ OR cid == %@", parentCid.rawValue, parentCid.rawValue)
        let notDeleted = NSPredicate(format: "deletedAt == nil")

        var subpredicates: [NSPredicate] = [
            matchParentId, notDeleted
        ]

        request.predicate = NSCompoundPredicate(type: .and, subpredicates: subpredicates)
        return request
    }

    static func load(cid: ChannelId, context: NSManagedObjectContext) -> ChannelDTO? {
        let request = fetchRequest(for: cid)
        return load(by: request, context: context).first
    }

    static func load(cids: [ChannelId], context: NSManagedObjectContext) -> [ChannelDTO] {
        guard !cids.isEmpty else { return [] }
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.predicate = NSPredicate(format: "cid IN %@", cids.map(\.rawValue))
        return load(by: request, context: context)
    }

    /// Fetches all channels that have MLS encryption enabled.
    /// Used by E2eRepository to build the cursor map for POST /v1/e2ee/sync.
    static func fetchAllMlsEnabled(context: NSManagedObjectContext) -> [ChannelDTO] {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.predicate = NSPredicate(format: "mlsEnabled == YES")
        return (try? context.fetch(request)) ?? []
    }
    
    /// Fetches all channels that have MLS encryption enabled and user joined.
    /// Used by E2eRepository to build the cursor map for POST /v1/e2ee/sync.
    static func fetchAllJoinedMlsEnabled(context: NSManagedObjectContext) -> [ChannelDTO] {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        let joinedRoles = [
            MemberRole.owner.rawValue,
            MemberRole.admin.rawValue,
            MemberRole.moderator.rawValue,
            MemberRole.member.rawValue
        ]
        request.predicate = NSPredicate(
            format: "mlsEnabled == YES AND deletedAt == nil AND membership != nil AND membership.channelRoleRaw IN %@ AND (membership.isBanned == nil OR membership.isBanned == NO) AND (membership.isBlocked == nil OR membership.isBlocked == NO)",
            joinedRoles
        )
        return (try? context.fetch(request)) ?? []
    }

    static func loadOrCreate(cid: ChannelId, context: NSManagedObjectContext, cache: PreWarmedCache?) -> ChannelDTO {
        if let cachedObject = cache?.model(for: cid.rawValue, context: context, type: ChannelDTO.self) {
            return cachedObject
        }

        let request = fetchRequest(for: cid)
        if let existing = load(by: request, context: context).first {
            return existing
        }

        let new = NSEntityDescription.insertNewObject(into: context, for: request)
        let now = Date().bridgeDate
        new.cid = cid.rawValue
        new.typeRawValue = cid.type.rawValue
        new.createdAt = now
        new.updatedAt = now
        new.defaultSortingAt = now
        return new
    }
}

// MARK: - EphemeralValuesContainer

extension ChannelDTO: EphemeralValuesContainer {
    func resetEphemeralValues() {
        currentlyTypingUsers.removeAll()
        watchers.removeAll()
        watcherCount = 0
    }
}

// MARK: - E2EE / Topic MLS group resolution

extension ChannelDTO {
    /// The cid of the channel whose MLS group encrypts/decrypts this channel's messages.
    ///
    /// Canonical metadata distinguishes isolated/gated topics from topics sharing their
    /// parent. Old stores without this metadata retain the parent/self fallback.
    var mlsGroupCid: String {
        if gate?.boolValue == true { return cid }
        if let e2eeGroupId, e2eeGroupId == cid || e2eeGroupId == parentcid { return e2eeGroupId }
        if let parentcid, !parentcid.isEmpty {
            return parentcid
        }
        return cid
    }

    /// Whether messages in this channel are end-to-end encrypted.
    ///
    /// A non-gated topic can inherit its parent's encryption flag. An isolated topic
    /// follows its own flag and must never inherit encryption from an unrelated scope.
    var isE2eeEnabled: Bool {
        if mlsEnabled {
            return true
        }
        guard let parentcid, !parentcid.isEmpty, mlsGroupCid == parentcid else {
            return false
        }
        if let parent {
            return parent.mlsEnabled
        }
        guard let context = managedObjectContext,
              let parentCid = try? ChannelId(cid: parentcid) else {
            return false
        }
        return ChannelDTO.load(cid: parentCid, context: context)?.mlsEnabled ?? false
    }

    /// Touches non-gated child topics when their parent transitions `mlsEnabled: false -> true`
    /// so any open `ChannelController` observing a child topic refreshes its `isE2eeEnabled`
    /// snapshot live without mutating the topic's own `mlsEnabled` flag.
    func notifyInheritedTopicsOfParentMlsEnabled(enabledAt: DBDate?) {
        guard mlsEnabled, let context = managedObjectContext else { return }
        var candidates = topics ?? []
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.predicate = NSPredicate(format: "parentcid == %@", cid)
        if let fetched = try? context.fetch(request) {
            candidates.formUnion(fetched)
        }
        let touchDate = enabledAt ?? updatedAt
        for topic in candidates where topic.mlsGroupCid == cid {
            if topic.parent == nil {
                topic.parent = self
            }
            if let enabledAt, topic.mlsEnabledAt == nil {
                topic.mlsEnabledAt = enabledAt
            }
            topic.updatedAt = touchDate
        }
    }
    /// Cascades an authoritative parent `e2eeInviteJoinMode` update to non-gated child topics
    /// (`gate != true`) so local topic snapshots remain consistent even before per-topic WS events arrive.
    func cascadeInheritedTopicsInviteJoinMode(_ mode: E2eeInviteJoinMode, updatedAt: DBDate) {
        guard mlsEnabled, typeRawValue != ChannelType.topic.rawValue, let context = managedObjectContext else { return }
        var candidates = topics ?? []
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
        request.predicate = NSPredicate(format: "parentcid == %@", cid)
        if let fetched = try? context.fetch(request) {
            candidates.formUnion(fetched)
        }
        for topic in candidates where topic.gate?.boolValue != true {
            if topic.parent == nil {
                topic.parent = self
            }
            if topic.e2eeInviteJoinModeRaw != mode.rawValue {
                topic.e2eeInviteJoinModeRaw = mode.rawValue
                topic.updatedAt = updatedAt
            }
        }
    }
}

// MARK: Saving and loading the data

extension NSManagedObjectContext {
    func saveChannelList(
        payload: ChannelListPayload,
        query: ChannelListQuery?
    ) -> [ChannelDTO] {
        let cache = payload.getPayloadToModelIdMappings(context: self)

        if let users = payload.users, !users.isEmpty {
            let resolvedProjectId = payload.channels.first?.channel.cid.projectId
                ?? currentUser?.users.first?.projectId
                ?? ""
            mergeProfileSnapshots(users, projectId: resolvedProjectId, cache: cache)
        }

        // The query will be saved during `saveChannel` call
        // but in case this query does not have any channels,
        // the query won't be saved, which will cause any future
        // channels to not become linked to this query
        if let query = query {
            _ = saveQuery(query: query)
        }

        return payload.channels.compactMapLoggingError { channelPayload in
            try saveChannel(payload: channelPayload, query: query, cache: cache)
        }
    }

    func saveChannel(
        payload: ChannelDetailPayload,
        query: ChannelListQuery?,
        cache: PreWarmedCache?
    ) throws -> ChannelDTO {
        let dto = ChannelDTO.loadOrCreate(cid: payload.cid, context: self, cache: cache)

        if let name = payload.name {
            dto.name = name
        }

        if let description = payload.cDescription {
            dto.cDescription = description
        }

        if let imageURL = payload.imageURL {
            dto.imageURL = imageURL
        }

        dto.typeRawValue = payload.typeRawValue
        if let config = payload.config {
            dto.config = config.asDTO(context: self, cid: dto.cid)
        }
        if let ownCapabilities = payload.ownCapabilities {
            dto.ownCapabilities = ownCapabilities
        }

        if let memberCapabilities = payload.memberCapabilities {
            dto.memberCapabilities = memberCapabilities
        }

        if let parentCid = payload.parentcid {
            dto.parentcid = parentCid.rawValue
            if let parentChannelDTO = ChannelDTO.load(cid: parentCid, context: self) {
                dto.parent = parentChannelDTO
            }
        }

        if let isCloseTopic = payload.isClosedTopic {
            dto.isClosedTopic = isCloseTopic
        }

        if let isTopicEnable = payload.topicsEnabled {
            dto.topicsEnabled = isTopicEnable
        }

        if let filterWords = payload.filterWords {
            dto.filterWords = filterWords
        }

        if let saveMessage = payload.saveMessage {
            dto.saveMessage = saveMessage
        }

        if let scope = payload.e2eeGroupId { dto.e2eeGroupId = scope.rawValue }
        if let gate = payload.gate { dto.gate = NSNumber(value: gate) }

        dto.createdAt = payload.createdAt.bridgeDate
        dto.deletedAt = payload.deletedAt?.bridgeDate
        dto.updatedAt = payload.updatedAt.bridgeDate

        if dto.defaultSortingAt == nil {
            dto.defaultSortingAt = dto.createdAt
        }

        if let lastMessageAt = payload.lastMessageAt {
            dto.lastMessageAt = payload.lastMessageAt?.bridgeDate

            if dto.defaultSortingAt.compare(lastMessageAt) == .orderedAscending {
                dto.defaultSortingAt = lastMessageAt.bridgeDate
            }
        }

        dto.memberCount = Int64(clamping: payload.memberCount)

        // Because `truncatedAt` is used, client side, for both truncation and channel hiding cases, we need to avoid using the
        // value returned by the Backend in some cases.
        //
        // Whenever our Backend is not returning a value for `truncatedAt`, we simply do nothing. It is possible that our
        // DTO already has a value for it if it has been hidden in the past, but we are not touching it.
        //
        // Whenever we do receive a value from our Backend, we have 2 options:
        //  1. If we don't have a value for `truncatedAt` in the DTO -> We set the date from the payload
        //  2. If we have a value for `truncatedAt` in the DTO -> We pick the latest date.
        if let newTruncatedAt = payload.truncatedAt {
            let canUpdateTruncatedAt = dto.truncatedAt.map { $0.bridgeDate < newTruncatedAt } ?? true
            if canUpdateTruncatedAt {
                dto.truncatedAt = newTruncatedAt.bridgeDate
            }
        }

        // Backend only returns a boolean for hidden state
        // on channel query and channel list query
        if let isHidden = payload.isHidden {
            dto.isHidden = isHidden
        }

        if let isPublic = payload.isPublic {
            dto.isPublic = isPublic
        }

        dto.cooldownDuration = payload.cooldownDuration
        dto.team = payload.team

        if let createdByPayload = payload.createdBy {
            let creatorDTO = try saveUser(payload: createdByPayload, projectId: payload.cid.projectId)
            dto.createdBy = creatorDTO
        }

        try payload.members?.forEach { memberPayload in
            let member = try saveMember(payload: memberPayload, channelId: payload.cid, query: nil, cache: cache)
            dto.members.insert(member)
        }


        if let query = query {
            let queryDTO = saveQuery(query: query)
            queryDTO.channels.insert(dto)
        }

        let didEnableMls = !dto.mlsEnabled && payload.mlsEnabled
        dto.mlsEnabled = payload.mlsEnabled
        if let mlsEnabledAt = payload.mlsEnabledAt {
            dto.mlsEnabledAt = mlsEnabledAt.bridgeDate
        }

        if let mlsEpoch = payload.mlsEpoch ?? payload.e2ee?.epoch {
            dto.mlsEpoch = mlsEpoch
        }

        if !payload.mlsEnabled {
            dto.e2eeInviteJoinModeRaw = nil
            dto.mlsGroupGeneration = nil
        } else {
            if let mode = payload.e2eeInviteJoinMode {
                let modeChanged = dto.e2eeInviteJoinModeRaw != mode.rawValue
                dto.e2eeInviteJoinModeRaw = mode.rawValue
                if modeChanged {
                    dto.cascadeInheritedTopicsInviteJoinMode(mode, updatedAt: payload.updatedAt.bridgeDate)
                }
            }
            if let generation = payload.e2ee?.groupGeneration {
                dto.mlsGroupGeneration = NSNumber(value: generation)
            }
        }

        if didEnableMls {
            dto.notifyInheritedTopicsOfParentMlsEnabled(enabledAt: dto.mlsEnabledAt)
        }

        return dto
    }

    func saveChannel(
        payload: ChannelPayload,
        query: ChannelListQuery?,
        cache: PreWarmedCache?
    ) throws -> ChannelDTO {
        try self.saveChannel(payload: payload, query: query, cache: cache, shouldSavePinnedMessage: false)
    }

    func saveChannel(
        payload: ChannelPayload,
        query: ChannelListQuery?,
        cache: PreWarmedCache?,
        shouldSavePinnedMessage: Bool = false
    ) throws -> ChannelDTO {
        if let users = payload.users, !users.isEmpty {
            mergeProfileSnapshots(users, projectId: payload.channel.cid.projectId, cache: cache)
        }
        let dto = try saveChannel(payload: payload.channel, query: query, cache: cache)

        let reads = Set(
            try payload.channelReads.map {
                try saveChannelRead(payload: $0, for: payload.channel.cid, cache: cache)
            }
        )
        dto.reads.subtracting(reads).forEach { delete($0) }
        dto.reads = reads

        // Guard against middle-message gaps when a channel list or watched-channel refresh
        // brings a newer multi-message page while stale older messages remain cached before
        // the incoming window (even if one or more newer realtime messages overlap the page).
        // Detaching the stale pre-gap window lets upward pagination backfill the missing
        // middle contiguously from the server without dropping older-page pagination results.
        //
        // No-Blank-Timeline Guard: if the incoming page consists solely of pending undecrypted
        // E2EE ciphertexts while this channel already holds visible decrypted rows, keep the
        // existing decrypted messages attached and do not advance `oldestMessageAt` past them
        // before `scope_sync` commits the new plaintexts.
        let preserveDecryptedTimeline = shouldPreserveExistingDecryptedMessages(
            in: dto,
            for: payload.messages
        )
        if dto.saveMessage, payload.messages.count > 1, !preserveDecryptedTimeline,
           let payloadOldest = payload.messages.min(by: { $0.createdAt < $1.createdAt }) {
            let existingRemote = dto.messages.filter { !$0.isLocalOnly }
            if !existingRemote.isEmpty {
                let existingIds = Set(existingRemote.map(\.id))
                let payloadIds = Set(payload.messages.map(\.id))
                let existingBefore = existingRemote.filter {
                    !payloadIds.contains($0.id) && $0.createdAt.bridgeDate < payloadOldest.createdAt
                }
                if !existingBefore.isEmpty, !existingIds.contains(payloadOldest.id) {
                    dto.messages = dto.messages.subtracting(existingBefore)
                    dto.oldestMessageAt = payloadOldest.createdAt.bridgeDate
                }
            }
        }

        var savedMessagesById: [MessageId: MessageDTO] = [:]
        try payload.messages.forEach {
            let message = try saveMessage(payload: $0, channelDTO: dto, syncOwnReactions: true, cache: cache)
            savedMessagesById[message.id] = message
        }

        if dto.needsPreviewUpdate(payload) {
            let fetchedPreview = preview(for: payload.channel.cid)
            let authoritativePreview = payload.newestMessage
                .flatMap { savedMessagesById[$0.id] }
                .flatMap { message in
                    MessageDTO.isEligibleChannelPreview(
                        message,
                        cid: payload.channel.cid.rawValue,
                        context: self
                    ) ? message : nil
                }

            // Bellboy returns channel messages in chronological order. The last payload message
            // is therefore authoritative when timestamps tie. Preserve a newer local pending
            // preview that is not part of the server payload.
            if let authoritativePreview {
                let payloadMessageIds = Set(savedMessagesById.keys)
                let currentPreviewDate = fetchedPreview.map {
                    ($0.locallyCreatedAt ?? $0.createdAt).bridgeDate
                } ?? .distantPast
                let authoritativeDate = (
                    authoritativePreview.locallyCreatedAt ?? authoritativePreview.createdAt
                ).bridgeDate
                let currentIsFromPayload = fetchedPreview.map { payloadMessageIds.contains($0.id) } ?? false

                if authoritativeDate > currentPreviewDate ||
                    (authoritativeDate == currentPreviewDate && currentIsFromPayload) {
                    dto.previewMessage = authoritativePreview
                } else {
                    dto.previewMessage = fetchedPreview
                }
            } else {
                dto.previewMessage = fetchedPreview
            }
        }

        if preserveDecryptedTimeline {
            let preservedOldest = dto.messages
                .filter { !$0.isLocalOnly && $0.decryptedMessage != nil && !$0.isHardDeleted && $0.deletedAt == nil }
                .map { $0.createdAt.bridgeDate }
                .min()
            let payloadOldest = payload.messages.map(\.createdAt).min()
            let candidates = [dto.oldestMessageAt?.bridgeDate, preservedOldest, payloadOldest].compactMap { $0 }
            if let floorOldest = candidates.min() {
                dto.oldestMessageAt = floorOldest.bridgeDate
            }
        } else {
            dto.updateOldestMessageAt(payload: payload)
        }
        if shouldSavePinnedMessage {
            dto.pinnedMessages.removeAll()
            try (payload.pinnedMessages ?? []).forEach {
                let message = try saveMessage(payload: $0, channelDTO: dto, syncOwnReactions: true, cache: cache)
                dto.pinnedMessages.insert(message)
            }
        }

        if let membership = payload.membership {
            let membership = try saveMember(payload: membership, channelId: payload.channel.cid, query: nil, cache: cache)
            dto.membership = membership
        } else if let member = payload.channel.members?.first(where: { $0.userId == dto.membership?.user.userId }) {
            dto.membership = try saveMember(payload: member, channelId: payload.channel.cid, query: nil, cache: cache)
        }
        
        if let topics = payload.topics {
            try topics.forEach {
                let topics = try saveChannel(payload: $0, query: nil, cache: cache)
                dto.topics?.insert(topics)
            }
        }

        dto.updateDefaultSortingAt()

        dto.watcherCount = Int64(clamping: payload.watcherCount ?? 0)

        if let watchers = payload.watchers {
            // We don't call `removeAll` on watchers since user could've requested
            // a different page
            try watchers.forEach {
                let user = try saveUser(payload: $0, projectId: payload.channel.cid.projectId)
                user.isOnline = true
                dto.watchers.insert(user)
            }
            // Set offline for user don't have in list watcher
            for member in dto.members.filter({ member in
                return !watchers.contains(where: { $0.userId == member.user.userId })
            }) {
                member.user.isOnline = false
            }
        }
        // We don't reset `watchers` array if it's missing
        // since that can mean that user didn't request watchers
        // This is done in `ChannelUpdater.channelWatchers` func
        // Update name for direct message channel
        if payload.channel.isDirectMessageChannel, dto.name.isEmptyOrNil {
            let currentUserId = dto.membership?.user.userId
            let otherMembers = dto.members.filter({ $0.user.userId != currentUserId })
            dto.name = otherMembers.first?.user.name ?? otherMembers.first?.user.userId
        }

        if let isPinned = payload.isPinned {
            dto.isPinned = isPinned
        }

        return dto
    }

    func channel(cid: ChannelId) -> ChannelDTO? {
        ChannelDTO.load(cid: cid, context: self)
    }

    func delete(query: ChannelListQuery) {
        guard let dto = channelListQuery(filterHash: query.filter.filterHash) else { return }

        delete(dto)
    }

    func cleanChannels(cids: Set<ChannelId>) {
        let channels = ChannelDTO.load(cids: Array(cids), context: self)
        for channelDTO in channels {
            channelDTO.resetEphemeralValues()
            channelDTO.messages.removeAll()
            channelDTO.members.removeAll()
            channelDTO.pinnedMessages.removeAll()
            channelDTO.reads.removeAll()
            channelDTO.oldestMessageAt = nil
        }
    }

    func removeChannels(cids: Set<ChannelId>) {
        let channels = ChannelDTO.load(cids: Array(cids), context: self)
        channels.forEach(delete)
    }

    func updateComposerUnsentContent(in cid: ChannelId, content: ComposerContent?) {
        let channel = ChannelDTO.load(cid: cid, context: self)
        channel?.composerUnsentContent = content?.asDTO(context: self,
                                                        projectId: cid.projectId)
    }

    /// No-Blank-Timeline Guard: returns `true` when `channelDTO` already holds visible decrypted
    /// messages while every incoming message in `incomingMessages` is a pending undecrypted E2EE
    /// ciphertext (hidden under Option A until `scope_sync` commits plaintext).
    func shouldPreserveExistingDecryptedMessages(
        in channelDTO: ChannelDTO,
        for incomingMessages: [MessagePayload]
    ) -> Bool {
        guard !incomingMessages.isEmpty else { return false }
        let hasExistingDecrypted = channelDTO.messages.contains {
            !$0.isLocalOnly
                && $0.decryptedMessage != nil
                && !$0.isHardDeleted
                && $0.deletedAt == nil
        }
        guard hasExistingDecrypted else { return false }

        let encryptedPayloads = incomingMessages.filter {
            $0.encryptedData != nil
                && $0.deletedAt == nil
                && $0.type != .deleted
                && $0.type != .system
        }
        guard encryptedPayloads.count == incomingMessages.count else { return false }

        let incomingIds = Set(encryptedPayloads.map(\.id))
        let existingById: [String: MessageDTO] = channelDTO.messages
            .filter { incomingIds.contains($0.id) }
            .reduce(into: [:]) { result, dto in
                result[dto.id] = dto
            }
        let existingDecrypts = (try? MessageDecryptDTO.load(messageIds: incomingIds, context: self)) ?? [:]

        for message in encryptedPayloads {
            if let existing = existingById[message.id] {
                if existing.e2eeTerminalState == .terminalUnavailable {
                    return false
                }
                if existing.decryptedMessage != nil {
                    return false
                }
            }
            if let cipherBytes = message.encryptedData,
               let decrypt = existingDecrypts[message.id] {
                let hash = Data(SHA256.hash(data: Data(cipherBytes)))
                if decrypt.ciphertextHash == nil || decrypt.ciphertextHash == hash {
                    return false
                }
            }
        }

        return true
    }
}

// To get the data from the DB

extension ChannelDTO {
    static func channelListFetchRequest(
        query: ChannelListQuery,
        clientConfig: ErmisClientConfig
    ) -> NSFetchRequest<ChannelDTO> {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)

        // Fetch results controller requires at least one sorting descriptor.
        let sortDescriptors = query.sort.compactMap { $0.key.sortDescriptor(isAscending: $0.isAscending) }
        request.sortDescriptors = sortDescriptors.isEmpty ? [ChannelListSortingKey.defaultSortDescriptor] : sortDescriptors

        let matchingQuery = NSPredicate(format: "ANY queries.filterHash == %@", query.filter.filterHash)
        let notDeleted = NSPredicate(format: "deletedAt == nil")

        var subpredicates: [NSPredicate] = [
            matchingQuery, notDeleted
        ]

        // If a hidden filter is not provided, we add a default hidden filter == 0.
        // The backend appends a `hidden: false` filter when it's not specified, so we need to do the same.
        if query.filter.hiddenFilterValue == nil {
            subpredicates.append(NSPredicate(format: "\(#keyPath(ChannelDTO.isHidden)) == 0"))
        }

        if clientConfig.isChannelAutomaticFilteringEnabled, let filterPredicate = query.filter.predicate {
            subpredicates.append(filterPredicate)
        }

        request.predicate = NSCompoundPredicate(type: .and, subpredicates: subpredicates)
        request.fetchLimit = query.shouldLoadAllChannels ? 0 : query.pagination.pageSize
        request.fetchBatchSize = query.pagination.pageSize
        return request
    }
    
    static func topicListFetchRequest(
        parentCid: ChannelId,
        query: ChannelListQuery
    ) -> NSFetchRequest<ChannelDTO> {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)

        // Fetch results controller requires at least one sorting descriptor.
        let sortDescriptors = query.sort.compactMap { $0.key.sortDescriptor(isAscending: $0.isAscending) }
        request.sortDescriptors = sortDescriptors.isEmpty ? [ChannelListSortingKey.defaultSortDescriptor] : sortDescriptors

        let matchParentId = NSPredicate(format: "parentcid == %@ OR cid == %@", parentCid.rawValue, parentCid.rawValue)
        let notDeleted = NSPredicate(format: "deletedAt == nil")

        var subpredicates: [NSPredicate] = [
            matchParentId, notDeleted
        ]
        
        request.predicate = NSCompoundPredicate(type: .and, subpredicates: subpredicates)
        request.fetchLimit = query.shouldLoadAllChannels ? 0 : query.pagination.pageSize
        request.fetchBatchSize = query.pagination.pageSize
        return request
    }
    
    static func loadTopics(
        parentCid: String,
        sort: [Sorting<ChannelListSortingKey>],
        context: NSManagedObjectContext,
    ) -> [ChannelDTO] {
        let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)

        // Fetch results controller requires at least one sorting descriptor.
        let sortDescriptors = sort.compactMap { $0.key.sortDescriptor(isAscending: $0.isAscending) }
        request.sortDescriptors = sortDescriptors.isEmpty ? [ChannelListSortingKey.defaultSortDescriptor] : sortDescriptors
        let matchParentId = NSPredicate(format: "parentcid == %@ OR cid == %@", parentCid, parentCid)
        let notDeleted = NSPredicate(format: "deletedAt == nil")

        var subpredicates: [NSPredicate] = [
            matchParentId, notDeleted
        ]

        request.predicate = NSCompoundPredicate(type: .and, subpredicates: subpredicates)
        return load(by: request, context: context)

    }
}

extension ChannelDTO {
    /// Snapshots the current state of `ChannelDTO` and returns an immutable model object from it.
    func asModel() throws -> Channel { try .create(fromDTO: self, depth: 0) }

    /// Snapshots the current state of `ChannelDTO` and returns an immutable model object from it if the dependency depth
    /// limit has not been reached
    func relationshipAsModel(depth: Int) throws -> Channel? {
        do {
            return try .create(fromDTO: self, depth: depth + 1)
        } catch {
            if error is RecursionLimitError { return nil }
            throw error
        }
    }
}

extension Channel {
    /// Create a ChannelModel struct from its DTO
    fileprivate static func create(fromDTO dto: ChannelDTO, depth: Int) throws -> Channel {
        guard ErmisRuntimeCheck.canFetchRelationship(currentDepth: depth) else {
            throw RecursionLimitError()
        }
        guard let cid = try? ChannelId(cid: dto.cid), let context = dto.managedObjectContext else {
            throw InvalidModel(dto)
        }
        
        var parentCid: ChannelId? = nil
        if dto.parentcid != nil, let parentCidValidated = try? ChannelId(cid: dto.parentcid!) {
            parentCid = parentCidValidated
        }
        
        let reads: [ChannelRead] = try dto.reads.map { try $0.asModel() }

        let unreadCount: () -> ChannelUnreadCount = {
            guard dto.isValid, let currentUser = context.currentUser else {
                return .noUnread
            }

            guard currentUser.user(of: cid.projectId)?.isValid == true,
                  let user = currentUser.user(of: cid.projectId) else {
                return .noUnread
            }

            let currentUserRead = reads.first(where: { $0.user.userId == user.userId })

            let rawUnreadMessages = currentUserRead?.unreadMessagesCount ?? 0
            let allUnreadMessages = BlockedUserFilter.adjustUnreadCount(
                cid: dto.cid,
                rawUnread: rawUnreadMessages,
                lastReadAt: currentUserRead?.lastReadAt,
                messages: dto.messages,
                blockedUserIds: context.blockedUserIds,
                currentUserId: user.userId
            )

            do {
                return ChannelUnreadCount(
                    messages: allUnreadMessages
                )
            } catch {
                log.error("Failed to fetch unread counts for channel `\(cid)`. Error: \(error)")
                return .noUnread
            }
        }

        let fetchMessages: () -> [ChatMessage] = {
            guard dto.isValid else { return [] }
            return MessageDTO
                .load(
                    for: dto.cid,
                    limit: dto.managedObjectContext?.localCachingSettings?.channel.latestMessagesLimit ?? 25,
                    deletedMessagesVisibility: dto.managedObjectContext?.deletedMessagesVisibility ?? .alwaysHidden,
                    shouldShowShadowedMessages: dto.managedObjectContext?.shouldShowShadowedMessages ?? false,
                    context: context
                )
                .compactMap { try? $0.relationshipAsModel(depth: depth) }
        }

        let fetchTopic: () -> [Channel] = {
            guard dto.isValid else { return [] }
            return ChannelDTO
                .loadTopics(parentCid: dto.cid, sort: [
                    Sorting<ChannelListSortingKey>(key: .parentcid, isAscending: true),
                    Sorting<ChannelListSortingKey>(key: .isPinned, isAscending: false),
                    Sorting<ChannelListSortingKey>(key: .default, isAscending: false)
                ], context: context)
                .compactMap { try? $0.relationshipAsModel(depth: depth) }
        }

        let fetchLatestMessageFromUser: () -> ChatMessage? = {
            guard dto.isValid, let currentUser = context.currentUser,
                  let user = currentUser.user(of: cid.projectId) else { return nil }

            return try? MessageDTO
                .loadLastMessage(
                    from: user.userId,
                    in: dto.cid,
                    context: context
                )?
                .relationshipAsModel(depth: depth)
        }

        let fetchWatchers: () -> [ChatUser] = {
            UserDTO
                .loadLastActiveWatchers(cid: cid, context: context)
                .compactMap { try? $0.asModel() }
        }

        let fetchMembers: () -> [ChannelMember] = {
            MemberDTO
                .loadLastActiveMembers(cid: cid, context: context)
                .compactMap { try? $0.asModel() }
        }
        
        let config = try? dto.config?.asModel()
        let  ownCapabilities = dto.ownCapabilities ?? []
        let memberCapabilities = dto.memberCapabilities ?? []
        let filterWords = dto.filterWords ?? []

        return try Channel(
            cid: cid,
            parentCid: parentCid,
            name: dto.name,
            description: dto.cDescription,
            imageURL: dto.imageURL,
            saveMessage: dto.saveMessage,
            lastMessageAt: dto.lastMessageAt?.bridgeDate,
            defaultSortingAt: dto.defaultSortingAt.bridgeDate,
            createdAt: dto.createdAt.bridgeDate,
            updatedAt: dto.updatedAt.bridgeDate,
            deletedAt: dto.deletedAt?.bridgeDate,
            truncatedAt: dto.truncatedAt?.bridgeDate,
            isHidden: dto.isHidden,
            isPublic: dto.isPublic,
            isPinned: dto.isPinned,
            topicEnabled: dto.topicsEnabled,
            isClosedTopic: dto.isClosedTopic,
            createdBy: dto.createdBy?.asModel(),
            config: dto.config?.asModel(),
            ownCapabilities: Set((dto.ownCapabilities ?? []).compactMap(ChannelCapability.init(rawValue:))),
            memberCapabilities: Set((dto.memberCapabilities ?? []).compactMap(ChannelCapability.init(rawValue:))),
            filterWords: Set((dto.filterWords ?? [])),
            lastActiveMembers: { fetchMembers() },
            membership: dto.membership.map { try $0.asModel() },
            currentlyTypingUsers: {
                let blockedUserIds = context.blockedUserIds
                let currentUserId = context.currentUser?.user(of: cid.projectId)?.userId
                return Set(
                    dto.currentlyTypingUsers
                        .filter { typingUser in
                            !BlockedUserFilter.isHiddenBlockedGroupMessage(
                                cid: dto.cid,
                                senderId: typingUser.userId,
                                typeRaw: nil,
                                blockedUserIds: blockedUserIds,
                                currentUserId: currentUserId
                            )
                        }
                        .compactMap { try? $0.asModel() }
                )
            },
            lastActiveWatchers: { fetchWatchers() },
            team: dto.team,
            unreadCount: { unreadCount() },
            watcherCount: Int(dto.watcherCount),
            memberCount: Int(dto.memberCount),
            reads: reads,
            cooldownDuration: Int(dto.cooldownDuration),
            //            invitedMembers: [],
            latestMessages: { fetchMessages() },
            parent: { try? dto.parent?.relationshipAsModel(depth: depth)},
            topics: { fetchTopic() },
            mlsEnabled: dto.mlsEnabled,
            mlsEnabledAt: dto.mlsEnabledAt?.bridgeDate,
            mlsEpoch: dto.mlsEpoch,
            gate: dto.gate?.boolValue ?? false,
            e2eeInviteJoinMode: dto.mlsEnabled ? dto.e2eeInviteJoinMode : nil,
            mlsGroupGeneration: dto.mlsEnabled ? dto.mlsGroupGeneration?.uint64Value : nil,
            lastMessageFromCurrentUser: { fetchLatestMessageFromUser() },
            pinnedMessages: {
                let blockedUserIds = context.blockedUserIds
                let currentUserId = context.currentUser?.user(of: cid.projectId)?.userId
                return dto.pinnedMessages
                    .filter { pinnedDTO in
                        !BlockedUserFilter.isHiddenBlockedGroupMessage(
                            cid: dto.cid,
                            senderId: pinnedDTO.user.userId,
                            typeRaw: pinnedDTO.type,
                            blockedUserIds: blockedUserIds,
                            currentUserId: currentUserId
                        )
                    }
                    .compactMap {
                        try? $0.relationshipAsModel(depth: depth)
                    }
                    .sorted(by: { $0.pinnedAt ?? Date() > $1.pinnedAt ?? Date() })
            },
            previewMessage: {
                let blockedUserIds = context.blockedUserIds
                let currentUserId = context.currentUser?.user(of: cid.projectId)?.userId
                if let preview = dto.previewMessage,
                   preview.channel?.cid == dto.cid,
                   preview.cid == nil || preview.cid == dto.cid,
                   !BlockedUserFilter.isHiddenBlockedGroupMessage(
                       cid: dto.cid,
                       senderId: preview.user.userId,
                       typeRaw: preview.type,
                       blockedUserIds: blockedUserIds,
                       currentUserId: currentUserId
                   ) {
                    return try? preview.relationshipAsModel(depth: depth)
                }
                if !blockedUserIds.isEmpty, BlockedUserFilter.isGroupChannelCid(dto.cid) {
                    return try? MessageDTO.preview(for: dto.cid, context: context)?.relationshipAsModel(depth: depth)
                }
                return nil
            },
            underlyingContext: dto.managedObjectContext,
            composerUnsentContent: dto.composerUnsentContent?.asModel()
        )
    }
}

// MARK: - Topic
extension ChannelDTO {
    
}

// MARK: - Helpers

extension ChannelDTO {
    func cleanAllMessagesExcludingLocalOnly() {
        // Only clear message on channel that save message in Server
        if saveMessage {
            messages = messages.filter { $0.isLocalOnly }
        }
    }

    /// Updates the `oldestMessageAt` of the channel. It should only update if the current `oldestMessageAt` is not older already.
    /// This property is useful to filter out older pinned/quoted messages that do not belong to the regular channel query,
    /// but are already in the database.
    func updateOldestMessageAt(payload: ChannelPayload) {
        guard let payloadOldestMessageAt = payload.messages.map(\.createdAt).min() else { return }
        let isOlderThanCurrentOldestMessage = payloadOldestMessageAt < (oldestMessageAt?.bridgeDate ?? Date.distantFuture)
        if isOlderThanCurrentOldestMessage {
            oldestMessageAt = payloadOldestMessageAt.bridgeDate
        }
    }

    /// Returns `true` if the payload holds messages sent after the current channel preview.
    func needsPreviewUpdate(_ payload: ChannelPayload) -> Bool {
        guard let preview = previewMessage else {
            return true
        }
        if preview.channel?.cid != cid || (preview.cid != nil && preview.cid != cid) {
            return true
        }

        guard let newestMessage = payload.newestMessage else {
            return false
        }

        guard preview.id != newestMessage.id else { return false }
        return preview.createdAt.compare(newestMessage.createdAt) != .orderedDescending
    }
}
