//
// Copyright 2025 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation

/// A reaction is represented by a String with the following format: "userId/messageId/reactionType"
typealias ReactionString = String
extension ReactionString {
    var reactionUserId: String {
        split(separator: "/").first.map(String.init) ?? ""
    }

    var reactionType: String {
        split(separator: "/").last.map(String.init) ?? ""
    }
}

/// Persisted Option A E2EE display-state classifier on `MessageDTO`.
///
/// - `normal` (`0`): Plaintext, already decrypted, or pending undecrypted E2EE ciphertext
///   (hidden by `NSFetchedResultsController` while `encryptedData != nil && decryptedMessage == nil`).
/// - `terminalUnavailable` (`1`): Deterministically unrecoverable E2EE message (pre-join history,
///   past-epoch beyond retention, or forward-secrecy consumed) shown by FRC as unavailable even
///   across cold restarts.
enum E2eeMessageTerminalState: Int16 {
    case normal = 0
    case terminalUnavailable = 1
}

@objc(MessageDTO)
class MessageDTO: NSManagedObject {
    @NSManaged fileprivate var localMessageStateRaw: String?

    @NSManaged var id: String
    @NSManaged var cid: String?
    @NSManaged var text: String
    @NSManaged var encryptedData: Data?
    @NSManaged var e2eeTerminalStateRaw: Int16
    @NSManaged var mlsEpoch: Int64
    @NSManaged var mlsGroupGeneration: Int64
    @NSManaged var standardEventSequence: String?
    @NSManaged var pollData: Data?
    @NSManaged var e2eeCaptionEditData: Data?
    @NSManaged var type: String
    @NSManaged var command: String?
    @NSManaged var createdAt: DBDate
    @NSManaged var updatedAt: DBDate
    @NSManaged var deletedAt: DBDate?
    @NSManaged var textUpdatedAt: DBDate?
    @NSManaged var isHardDeleted: Bool
    @NSManaged var args: String?
    @NSManaged var parentMessageId: MessageId?
    @NSManaged var parentMessage: MessageDTO?
    @NSManaged var replyCount: Int32
    @NSManaged var isSilent: Bool
    @NSManaged var isShadowed: Bool
    @NSManaged var reactionScores: [String: Int]
    @NSManaged var reactionCounts: [String: Int]

    @NSManaged var latestReactions: [ReactionString]
    @NSManaged var ownReactions: [ReactionString]

    @NSManaged var translations: [String: String]?
    @NSManaged var originalLanguage: String?
    
    @NSManaged var decryptedMessage: MessageDecryptDTO?
    @NSManaged var moderationDetails: MessageModerationDetailsDTO?
    var isBounced: Bool {
        moderationDetails?.action == MessageModerationAction.bounce.rawValue
    }

    // Boolean flag that determines if the reply will be shown inside the thread query.
    // This boolean is used to control the pagination of the replies of a thread.
    @NSManaged var showInsideThread: Bool

    // Used for paginating newer replies while jumping to a mid-page.
    // We want to avoid new replies being inserted in the UI if we are in a mid-page.
    @NSManaged var newestReplyAt: DBDate?

    @NSManaged var user: UserDTO

    /// Use this property in case you want to read the mentioned users in the message.
    @NSManaged var mentionedUsers: Set<UserDTO>
    /// Use this property ONLY when creating/updating a message with new mentioned users.
    @NSManaged var mentionedUserIds: [String]
    @NSManaged var mentionedAll: Bool
    @NSManaged var pinnedAt: DBDate?

    @NSManaged var threadParticipants: NSOrderedSet
    @NSManaged var channel: ChannelDTO?
    @NSManaged var replies: Set<MessageDTO>
    @NSManaged var flaggedBy: CurrentUserDTO?
    @NSManaged var attachments: Set<AttachmentDTO>
    @NSManaged var stickerUrl: URL?
    @NSManaged var oldTexts: Set<MessageEditHistoryDTO>?
    @NSManaged var quotedMessage: MessageDTO?
    @NSManaged var quotedMessageId: MessageId?
    @NSManaged var forwardCid: String?
    @NSManaged var quotedBy: Set<MessageDTO>
    @NSManaged var searches: Set<MessageSearchQueryDTO>
    @NSManaged var previewOfChannel: ChannelDTO?

    /// If the message is sent by the current user, this field
    /// contains channel reads of other channel members (excluding the current user),
    /// where `read.lastRead >= self.createdAt`.
    ///
    /// If the message has a channel read of a member, it is considered as seen/read by
    /// that member.
    ///
    /// For messages authored NOT by the current user this field is always empty.
    @NSManaged var reads: Set<ChannelReadDTO>

    // The timestamp the message was created locally. Applies only for the messages of the current user.
    @NSManaged var locallyCreatedAt: DBDate?

    // We use `Date!` to replicate a required value. The value must be marked as optional in the CoreData model, because we change
    // it in the `willSave` phase, which happens after the validation.
    @NSManaged var defaultSortingKey: DBDate!

    override func willSave() {
        super.willSave()

        guard !isDeleted else {
            return
        }

        if let channel = channel, self.cid != channel.cid {
            self.cid = channel.cid
        }

        // Manually mark the channel as dirty to trigger the entity update and give the UI a chance
        // to reload the channel cell to reflect the updated preview.
        if let channel = previewOfChannel, !channel.hasChanges, !channel.isDeleted {
            let cid = channel.cid
            channel.cid = cid
        }

        prepareDefaultSortKeyIfNeeded()
    }

    /// Makes sure the `defaultSortingKey` value is computed and set.
    func prepareDefaultSortKeyIfNeeded() {
        let newSortingKey = locallyCreatedAt ?? createdAt
        if defaultSortingKey != newSortingKey {
            defaultSortingKey = newSortingKey
        }
    }

    /// Returns a fetch request for messages pending send.
    static func messagesPendingSendFetchRequest() -> NSFetchRequest<MessageDTO> {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.locallyCreatedAt, ascending: true)]

        let pendingSendMessage = NSPredicate(
            format: "localMessageStateRaw IN %@",
            [
                LocalMessageState.pendingSend.rawValue,
                LocalMessageState.pendingSendAfterE2eeEpochStale.rawValue
            ]
        )
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            pendingSendMessage,
            allAttachmentsAreUploadedOrEmptyPredicate()
        ])

        return request
    }

    /// Returns a fetch request for messages pending sync.
    static func messagesPendingSyncFetchRequest() -> NSFetchRequest<MessageDTO> {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.locallyCreatedAt, ascending: true)]
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(
                format: "localMessageStateRaw IN %@",
                [
                    LocalMessageState.pendingSync.rawValue,
                    LocalMessageState.pendingSyncAfterE2eeEpochStale.rawValue
                ]
            ),
            allAttachmentsAreUploadedOrEmptyPredicate()
        ])

        return request
    }

    static func allAttachmentsAreUploadedOrEmptyPredicate() -> NSCompoundPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: [
            .init(
                format: "SUBQUERY(attachments, $a, $a.localStateRaw == %@).@count == attachments.@count",
                LocalAttachmentState.uploaded.rawValue
            ),
            .init(format: "SUBQUERY(attachments, $a, $a.localStateRaw == nil).@count == attachments.@count")
        ])
    }

    /// Returns a predicate that filters out deleted message by other than the current user
    private static func onlyOwnDeletedMessagesPredicate() -> NSCompoundPredicate {
        .init(orPredicateWithSubpredicates: [
            // Non-deleted messages.
            nonDeletedMessagesPredicate(),
            // Deleted messages sent by current user excluding ephemeral ones.
            NSCompoundPredicate(andPredicateWithSubpredicates: [
                .init(format: "deletedAt != nil"),
                .init(format: "user.currentUser != nil"),
                .init(format: "type != %@", MessageType.ephemeral.rawValue)
            ])
        ])
    }

    private static func deletedMessagesPredicate(
        deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility
    ) -> NSPredicate {
        let deletedMessagesPredicate: NSPredicate

        switch deletedMessagesVisibility {
        case .alwaysHidden:
            deletedMessagesPredicate = nonDeletedMessagesPredicate()
        case .visibleForCurrentUser:
            deletedMessagesPredicate = onlyOwnDeletedMessagesPredicate()
        case .alwaysVisible:
            deletedMessagesPredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
                // Non-deleted messages
                nonDeletedMessagesPredicate(),
                // Deleted messages excluding ephemeral ones
                NSPredicate(format: "deletedAt != nil AND type != %@", MessageType.ephemeral.rawValue)
            ])
        }

        let ignoreHardDeletedMessagesPredicate = NSPredicate(
            format: "isHardDeleted == NO"
        )

        return NSCompoundPredicate(andPredicateWithSubpredicates: [
            deletedMessagesPredicate,
            ignoreHardDeletedMessagesPredicate
        ])
    }

    /// Returns a predicate that filters out all deleted messages
    private static func nonDeletedMessagesPredicate() -> NSPredicate {
        .init(format: "deletedAt == nil")
    }

    private static func channelPredicate(with cid: String) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            .init(format: "channel.cid == %@", cid),
            NSCompoundPredicate(orPredicateWithSubpredicates: [
                .init(format: "cid == nil"),
                .init(format: "cid == %@", cid)
            ])
        ])
    }

    private static func messageSentPredicate() -> NSPredicate {
        .init(format: "localMessageStateRaw == nil")
    }

    /// Returns predicate for displaying messages after the channel truncation date.
    private static func nonTruncatedMessagesPredicate() -> NSCompoundPredicate {
        .init(orPredicateWithSubpredicates: [
            .init(format: "channel.truncatedAt == nil"),
            .init(format: "createdAt > channel.truncatedAt")
        ])
    }

    /// Option A visibility gate: hides pending undecrypted E2EE rows while showing plaintext,
    /// decrypted E2EE messages, terminally unavailable E2EE messages (`e2eeTerminalStateRaw == 1`),
    /// deleted/system messages, and local pending-send messages.
    private static func visibleE2eeMessagesPredicate() -> NSPredicate {
        NSPredicate(
            format: "encryptedData == nil OR decryptedMessage != nil OR e2eeTerminalStateRaw == 1 OR deletedAt != nil OR type == %@ OR type == %@ OR localMessageStateRaw != nil",
            MessageType.deleted.rawValue,
            MessageType.system.rawValue
        )
    }

    /// Returns predicate for the channel preview message.
    private static func previewMessagePredicate(
        cid: String,
        includeShadowedMessages: Bool,
        blockedUserIds: Set<String> = [],
        currentUserId: String? = nil
    ) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            channelMessagesPredicate(
                for: cid,
                deletedMessagesVisibility: .alwaysHidden,
                shouldShowShadowedMessages: includeShadowedMessages,
                filterNewerMessages: false,
                blockedUserIds: blockedUserIds,
                currentUserId: currentUserId
            ),
            .init(format: "type != %@", MessageType.ephemeral.rawValue),
            .init(format: "type != %@", MessageType.error.rawValue)
        ])
    }

    /// Returns predicate with channel messages and replies that should be shown in channel.
    static func channelMessagesPredicate(
        for cid: String,
        deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility,
        shouldShowShadowedMessages: Bool,
        filterNewerMessages: Bool = true,
        blockedUserIds: Set<String> = [],
        currentUserId: String? = nil
    ) -> NSCompoundPredicate {
        let channelMessagePredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            .init(format: "parentMessageId == nil")
        ])

        let validTypes = [
            MessageType.regular.rawValue,
            MessageType.poll.rawValue,
            MessageType.reply.rawValue,
            MessageType.signal.rawValue,
            MessageType.sticker.rawValue,
            MessageType.ephemeral.rawValue,
            MessageType.system.rawValue,
            MessageType.deleted.rawValue,
            MessageType.error.rawValue
        ]

        let messageTypePredicate = NSCompoundPredicate(format: "type IN %@", validTypes)

        // Some pinned messages might be in the local database, but should not be fetched
        // if they do not belong to the regular channel query.
        let ignoreOlderMessagesPredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            .init(format: "channel.oldestMessageAt == nil"),
            .init(format: "createdAt >= channel.oldestMessageAt")
        ])

        let ignoreNotEndedCallMessagesPredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSCompoundPredicate(andPredicateWithSubpredicates: [
                .init(format: "type IN %@", [MessageType.signal.rawValue]),
                .init(format: "text MATCHES %@", "^2.*|3.*|5.*|6.*|7.*|8.*|9.*|10.*")
            ]),
            NSCompoundPredicate(notPredicateWithSubpredicate:
                    .init(format: "type IN %@", [MessageType.signal.rawValue])
            )
        ])

        var subpredicates = [
            channelPredicate(with: cid),
            channelMessagePredicate,
            messageTypePredicate,
            nonTruncatedMessagesPredicate(),
            ignoreOlderMessagesPredicate,
            ignoreNotEndedCallMessagesPredicate,
            deletedMessagesPredicate(deletedMessagesVisibility: deletedMessagesVisibility),
            visibleE2eeMessagesPredicate()
        ]

        if filterNewerMessages {
            // Used for paginating newer messages while jumping to a mid-page.
            // We want to avoid new messages being inserted in the UI if we are in a mid-page.
            let ignoreNewerMessagesPredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
                .init(format: "channel.newestMessageAt == nil"),
                .init(format: "createdAt <= channel.newestMessageAt")
            ])
            subpredicates.append(ignoreNewerMessagesPredicate)
        }

        if !shouldShowShadowedMessages {
            let ignoreShadowedMessages = NSPredicate(format: "isShadowed == NO")
            subpredicates.append(ignoreShadowedMessages)
        }

        if let blockedPredicate = BlockedUserFilter.blockedUsersPredicate(
            for: cid,
            blockedUserIds: blockedUserIds,
            currentUserId: currentUserId
        ) {
            subpredicates.append(blockedPredicate)
        }

        return .init(andPredicateWithSubpredicates: subpredicates)
    }

    /// Returns predicate with thread messages that should be shown in the thread.
    static func threadRepliesPredicate(
        for messageId: MessageId,
        deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility,
        shouldShowShadowedMessages: Bool,
        cid: String? = nil,
        blockedUserIds: Set<String> = [],
        currentUserId: String? = nil
    ) -> NSCompoundPredicate {
        let replyMessage = NSPredicate(format: "parentMessageId == %@", messageId)
        let shouldShowInsideThread = NSPredicate(format: "showInsideThread == YES")

        let ignoreNewerRepliesPredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            .init(format: "parentMessage.newestReplyAt == nil"),
            .init(format: "createdAt <= parentMessage.newestReplyAt")
        ])

        var subpredicates = [
            replyMessage,
            shouldShowInsideThread,
            ignoreNewerRepliesPredicate,
            deletedMessagesPredicate(deletedMessagesVisibility: deletedMessagesVisibility),
            nonTruncatedMessagesPredicate(),
            visibleE2eeMessagesPredicate()
        ]

        if !shouldShowShadowedMessages {
            let ignoreShadowedMessages = NSPredicate(format: "isShadowed == NO")
            subpredicates.append(ignoreShadowedMessages)
        }

        if let cid, let blockedPredicate = BlockedUserFilter.blockedUsersPredicate(
            for: cid,
            blockedUserIds: blockedUserIds,
            currentUserId: currentUserId
        ) {
            subpredicates.append(blockedPredicate)
        }

        return .init(andPredicateWithSubpredicates: subpredicates)
    }

    private static func sentMessagesPredicate(for cid: String) -> NSPredicate {
        NSCompoundPredicate(andPredicateWithSubpredicates: [
            channelPredicate(with: cid),
            messageSentPredicate(),
            nonTruncatedMessagesPredicate(),
            nonDeletedMessagesPredicate()
        ])
    }

    /// Returns a fetch request for messages from the channel with the provided `cid`.
    static func messagesFetchRequest(
        for cid: ChannelId,
        pageSize: Int,
        sortAscending: Bool = false,
        deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility,
        shouldShowShadowedMessages: Bool,
        blockedUserIds: Set<String> = [],
        currentUserId: String? = nil
    ) -> NSFetchRequest<MessageDTO> {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.defaultSortingKey, ascending: sortAscending)]
        request.predicate = channelMessagesPredicate(
            for: cid.rawValue,
            deletedMessagesVisibility: deletedMessagesVisibility,
            shouldShowShadowedMessages: shouldShowShadowedMessages,
            blockedUserIds: blockedUserIds,
            currentUserId: currentUserId
        )
        request.fetchLimit = pageSize
        request.fetchBatchSize = pageSize
        return request
    }

    /// Returns a fetch request for replies for the specified `parentMessageId`.
    static func repliesFetchRequest(
        for messageId: MessageId,
        pageSize: Int,
        sortAscending: Bool = false,
        deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility,
        shouldShowShadowedMessages: Bool,
        cid: ChannelId? = nil,
        blockedUserIds: Set<String> = [],
        currentUserId: String? = nil
    ) -> NSFetchRequest<MessageDTO> {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.defaultSortingKey, ascending: sortAscending)]
        request.predicate = threadRepliesPredicate(
            for: messageId,
            deletedMessagesVisibility: deletedMessagesVisibility,
            shouldShowShadowedMessages: shouldShowShadowedMessages,
            cid: cid?.rawValue,
            blockedUserIds: blockedUserIds,
            currentUserId: currentUserId
        )
        request.fetchLimit = pageSize
        request.fetchBatchSize = pageSize
        return request
    }

    static func messagesFetchRequest(
        for query: MessageSearchQuery,
        blockedUserIds: Set<String> = [],
        currentUserId: String? = nil,
        projectId: String? = nil
    ) -> NSFetchRequest<MessageDTO> {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        var predicates: [NSPredicate] = [
            NSPredicate(format: "ANY searches.filterHash == %@", query.filterHash),
            NSPredicate(format: "isHardDeleted == NO")
        ]
        if let blockedPredicate = BlockedUserFilter.blockedUsersSearchPredicate(
            blockedUserIds: blockedUserIds,
            currentUserId: currentUserId,
            projectId: projectId
        ) {
            predicates.append(blockedPredicate)
        }
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        let sortDescriptors = query.sort.compactMap { $0.key.sortDescriptor(isAscending: $0.isAscending) }
        request.sortDescriptors = sortDescriptors.isEmpty ? [MessageSearchSortingKey.defaultSortDescriptor] : sortDescriptors
        return request
    }

    /// Returns a fetch request for the dto with a specific `messageId`.
    static func message(withID messageId: MessageId) -> NSFetchRequest<MessageDTO> {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.defaultSortingKey, ascending: false)]
        request.predicate = NSPredicate(format: "id == %@", messageId)
        return request
    }

    private static func currentUserId(for cid: String, in context: NSManagedObjectContext) -> String? {
        guard let parsedCid = try? ChannelId(cid: cid) else { return nil }
        return context.currentUser?.user(of: parsedCid.projectId)?.userId
    }

    static func load(
        for cid: String,
        limit: Int,
        offset: Int = 0,
        deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility,
        shouldShowShadowedMessages: Bool,
        context: NSManagedObjectContext
    ) -> [MessageDTO] {
        let request = NSFetchRequest<MessageDTO>(entityName: entityName)
        request.predicate = channelMessagesPredicate(
            for: cid,
            deletedMessagesVisibility: deletedMessagesVisibility,
            shouldShowShadowedMessages: shouldShowShadowedMessages,
            blockedUserIds: context.blockedUserIds,
            currentUserId: currentUserId(for: cid, in: context)
        )
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.createdAt, ascending: false)]
        request.fetchLimit = limit
        request.fetchOffset = offset
        return load(by: request, context: context)
    }

    static func preview(for cid: String, context: NSManagedObjectContext) -> MessageDTO? {
        let request = NSFetchRequest<MessageDTO>(entityName: entityName)
        request.predicate = previewMessagePredicate(
            cid: cid,
            includeShadowedMessages: context.shouldShowShadowedMessages ?? false,
            blockedUserIds: context.blockedUserIds,
            currentUserId: currentUserId(for: cid, in: context)
        )
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.defaultSortingKey, ascending: false)]
        request.fetchOffset = 0
        request.fetchLimit = 10

        // A preview can be fetched again after inserting, editing or deleting a message
        // in the same transaction. FetchCache holds object IDs from the earlier fetch,
        // so it can return a deleted preview instead of the next remaining message.
        do {
            return try context.fetch(request).first
        } catch {
            log.error("[DATABASE] state=preview_load_failed \(PrivacySafeLogMetadata.errorFields(error))")
            return nil
        }
    }

    /// Checks the same constraints used by `preview(for:)` without relying on an in-transaction
    /// fetch order. Channel payloads use this when selecting their authoritative newest message,
    /// including two messages whose server timestamps are identical.
    static func isEligibleChannelPreview(
        _ message: MessageDTO,
        cid: String,
        context: NSManagedObjectContext
    ) -> Bool {
        previewMessagePredicate(
            cid: cid,
            includeShadowedMessages: context.shouldShowShadowedMessages ?? false,
            blockedUserIds: context.blockedUserIds,
            currentUserId: currentUserId(for: cid, in: context)
        ).evaluate(with: message)
    }

    static func load(id: String, context: NSManagedObjectContext) -> MessageDTO? {
        load(by: id, context: context).first
    }

    /// Fetches multiple `MessageDTO` rows in a single Core Data `IN %@` query.
    static func load(ids: Set<String>, context: NSManagedObjectContext) throws -> [String: MessageDTO] {
        guard !ids.isEmpty else { return [:] }
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.predicate = NSPredicate(format: "id IN %@", Array(ids))
        return try context.fetch(request).reduce(into: [:]) { result, dto in
            result[dto.id] = dto
        }
    }

    static func loadOrCreate(id: String, context: NSManagedObjectContext, cache: PreWarmedCache?) -> MessageDTO {
        if let cachedObject = cache?.model(for: id, context: context, type: MessageDTO.self) {
            return cachedObject
        }

        if let existing = load(id: id, context: context) {
            return existing
        }

        let request = fetchRequest(id: id)
        let new = NSEntityDescription.insertNewObject(into: context, for: request)
        new.id = id
        new.latestReactions = []
        new.ownReactions = []
        return new
    }

    /// Load replies for the specified `parentMessageId`.
    static func loadReplies(
        for messageId: MessageId,
        limit: Int,
        offset: Int = 0,
        context: NSManagedObjectContext
    ) -> [MessageDTO] {
        let request = NSFetchRequest<MessageDTO>(entityName: entityName)
        request.predicate = NSPredicate(format: "parentMessageId == %@", messageId)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.createdAt, ascending: false)]
        request.fetchLimit = limit
        request.fetchOffset = offset
        return load(by: request, context: context)
    }

    static func loadCurrentUserMessages(
        in cid: String,
        createdAtFrom: Date,
        createdAtThrough: Date,
        context: NSManagedObjectContext
    ) -> [MessageDTO] {
        let subpredicates: [NSPredicate] = [
            sentMessagesPredicate(for: cid),
            .init(format: "user.currentUser != nil"),
            .init(format: "createdAt > %@", createdAtFrom.bridgeDate),
            .init(format: "createdAt <= %@", createdAtThrough.bridgeDate)
        ]

        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.defaultSortingKey, ascending: false)]
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: subpredicates)

        return (try? context.fetch(request)) ?? []
    }

    static func countOtherUserMessages(
        in cid: String,
        createdAtFrom: Date,
        context: NSManagedObjectContext
    ) -> Int {
        let subpredicates: [NSPredicate] = [
            sentMessagesPredicate(for: cid),
            .init(format: "createdAt >= %@", createdAtFrom.bridgeDate),
            .init(format: "user.currentUser == nil")
        ]

        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.defaultSortingKey, ascending: false)]
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: subpredicates)

        return (try? context.count(for: request)) ?? 0
    }

    static func numberOfReads(for messageId: MessageId, context: NSManagedObjectContext) -> Int {
        let request = NSFetchRequest<ChannelReadDTO>(entityName: ChannelReadDTO.entityName)
        request.predicate = NSPredicate(format: "readMessagesFromCurrentUser.id CONTAINS %@", messageId)
        return (try? context.count(for: request)) ?? 0
    }

    static func loadLastMessage(from userId: String, in cid: String, context: NSManagedObjectContext) -> MessageDTO? {
        let request = NSFetchRequest<MessageDTO>(entityName: entityName)
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            channelPredicate(with: cid),
            .init(format: "user.id CONTAINS %@", userId),
            .init(format: "type != %@", MessageType.ephemeral.rawValue),
            .init(format: "type != %@", MessageType.system.rawValue),
            messageSentPredicate()
        ])
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.createdAt, ascending: false)]
        request.fetchLimit = 1
        return load(by: request, context: context).first
    }

    static func loadSendingMessages(context: NSManagedObjectContext) -> [MessageDTO] {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.locallyCreatedAt, ascending: false)]
        request.predicate = NSPredicate(
            format: "localMessageStateRaw IN %@",
            [
                LocalMessageState.sending.rawValue,
                LocalMessageState.sendingAfterE2eeEpochStale.rawValue
            ]
        )
        return load(by: request, context: context)
    }

    static func loadSyncingMessages(context: NSManagedObjectContext) -> [MessageDTO] {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.locallyCreatedAt, ascending: false)]
        request.predicate = NSPredicate(
            format: "localMessageStateRaw IN %@",
            [
                LocalMessageState.syncing.rawValue,
                LocalMessageState.syncingAfterE2eeEpochStale.rawValue
            ]
        )
        return load(by: request, context: context)
    }
}

// MARK: - State Helpers

extension MessageDTO {
    /// A possible additional local state of the message. Applies only for the messages of the current user.
    var localMessageState: LocalMessageState? {
        get { localMessageStateRaw.flatMap(LocalMessageState.init(rawValue:)) }
        set { localMessageStateRaw = newValue?.rawValue }
    }

    /// Typed Option A E2EE terminal display state persisted in Core Data Model v10.
    var e2eeTerminalState: E2eeMessageTerminalState {
        get { E2eeMessageTerminalState(rawValue: e2eeTerminalStateRaw) ?? .normal }
        set { e2eeTerminalStateRaw = newValue.rawValue }
    }

    /// True while this row is a received E2EE ciphertext waiting for decryption (hidden by Option A).
    var isPendingEncryptedE2ee: Bool {
        encryptedData != nil
            && decryptedMessage == nil
            && e2eeTerminalState != .terminalUnavailable
            && deletedAt == nil
            && type != MessageType.deleted.rawValue
            && type != MessageType.system.rawValue
            && localMessageStateRaw == nil
    }

    /// Invalidates the exact MLS network intent when the user creates another edit generation.
    /// The next background edit pass must encrypt and durably bind the new plaintext before POST.
    func invalidateE2eeNetworkIntentForNewEdit() {
        guard channel?.isE2eeEnabled == true else { return }
        encryptedData = nil
        mlsEpoch = 0
        mlsGroupGeneration = 0
        decryptedMessage?.ciphertextHash = nil
    }

    /// Discards an exact application-message intent only after Bellboy authoritatively rejected
    /// that same epoch. `mlsEpoch` is then repurposed (while ciphertext is nil) as Bellboy's
    /// durable minimum epoch the recovery sync must reach before one replacement may be generated.
    func prepareForE2eeEpochStaleRebind(
        _ rejection: E2eeMessageEpochStaleRejection,
        isEdit: Bool
    ) -> Bool {
        let expectedInFlightState: LocalMessageState = isEdit ? .syncing : .sending
        guard channel?.isE2eeEnabled == true,
              localMessageState == expectedInFlightState,
              encryptedData != nil,
              rejection.canRebind(intentEpoch: mlsEpoch) else {
            return false
        }
        encryptedData = nil
        mlsEpoch = rejection.currentGroupEpoch
        mlsGroupGeneration = 0
        decryptedMessage?.ciphertextHash = nil
        localMessageState = isEdit
            ? .pendingSyncAfterE2eeEpochStale
            : .pendingSendAfterE2eeEpochStale
        return true
    }

    var isLocalOnly: Bool {
        if let localMessageState = self.localMessageState {
            return localMessageState.isLocalOnly
        }

        return type == MessageType.ephemeral.rawValue || type == MessageType.error.rawValue
    }
}

extension NSManagedObjectContext: MessageDatabaseSession {
    func createNewMessage(
        in cid: ChannelId,
        messageId: MessageId?,
        text: String,
        command: String?,
        arguments: String?,
        parentMessageId: MessageId?,
        attachments: [AnyAttachmentPayload],
        stickerUrl: URL?,
        mentionedUserIds: [UserId],
        mentionedAll: Bool,
        isSilent: Bool,
        quotedMessageId: MessageId?,
        createdAt: Date?
    ) throws -> MessageDTO {
        guard let currentUserDTO = currentUser,
              let user = currentUserDTO.user(of: cid.projectId) else {
            throw ClientError.CurrentUserDoesNotExist()
        }

        guard let channelDTO = ChannelDTO.load(cid: cid, context: self) else {
            throw ClientError.ChannelDoesNotExist(cid: cid)
        }

        let message = MessageDTO.loadOrCreate(id: messageId ?? .newUniqueId, context: self, cache: nil)

        // We make `createdDate` 0.1 second bigger than Channel's most recent message
        // so if the local time is not in sync, the message will still appear in the correct position
        // even if the sending fails
        let createdAt = createdAt ?? (max(channelDTO.lastMessageAt?.addingTimeInterval(0.1).bridgeDate ?? Date(), Date()))
        message.locallyCreatedAt = createdAt.bridgeDate
        // It's fine that we're saving an incorrect value for `createdAt` and `updatedAt`
        // When message is successfully sent, backend sends the actual dates
        // and these are set correctly in `saveMessage`
        message.createdAt = createdAt.bridgeDate
        message.updatedAt = createdAt.bridgeDate

        message.cid = cid.rawValue
        if let stickerUrl {
            message.type = MessageType.sticker.rawValue
        } else {
            message.type = parentMessageId == nil ? MessageType.regular.rawValue : MessageType.reply.rawValue
        }
        message.text = text
        message.command = command
        message.args = arguments
        message.parentMessageId = parentMessageId
        message.isSilent = isSilent
        message.reactionScores = [:]
        message.reactionCounts = [:]

        message.attachments = Set(
            try attachments.enumerated().map { index, attachment in
                let id = AttachmentId(cid: cid, messageId: message.id, index: index)
                return try createNewAttachment(attachment: attachment, id: id)
            }
        )
        message.stickerUrl = stickerUrl
        message.mentionedUserIds = mentionedUserIds
        message.mentionedAll = mentionedAll
        message.quotedMessage = quotedMessageId.flatMap { MessageDTO.load(id: $0, context: self) }

        message.user = user
        message.channel = channelDTO

        let newLastMessageAt = max(channelDTO.lastMessageAt?.bridgeDate ?? createdAt, createdAt).bridgeDate
        channelDTO.lastMessageAt = newLastMessageAt
        channelDTO.defaultSortingAt = newLastMessageAt

        if let parentMessageId = parentMessageId,
           let parentMessageDTO = MessageDTO.load(id: parentMessageId, context: self) {
            parentMessageDTO.replies.insert(message)
            parentMessageDTO.replyCount += 1
        }

        // When the current user submits the new message that will be shown
        // in the channel for sending - make it a channel preview.
        if parentMessageId == nil {
            channelDTO.previewMessage = message
        }

        return message
    }

    func saveMessage(
        payload: MessagePayload,
        channelDTO: ChannelDTO,
        syncOwnReactions: Bool,
        cache: PreWarmedCache?
    ) throws -> MessageDTO {
        let cid = try ChannelId(cid: channelDTO.cid)
        let dto = MessageDTO.loadOrCreate(id: payload.id, context: self, cache: cache)
        if payload.encryptedData == nil, dto.encryptedData == nil,
           let incoming = payload.canonicalEventSequence, let previous = dto.standardEventSequence.flatMap(UInt64.init), previous > incoming {
            return dto // A later authoritative realtime version already owns this row.
        }
        let currentProjectUserId = currentUser?.user(of: cid.projectId)?.userId
        let isKnownForeignMessage = currentProjectUserId.map { $0 != payload.user.id } ?? false

        if (dto.localMessageState == .pendingSend || dto.localMessageState == .pendingSync),
           !isKnownForeignMessage {
            return dto
        }

        if isKnownForeignMessage {
            // Local send/edit/delete states are meaningful only for the current user's own
            // optimistic messages. Clear state left by older clients that allowed a foreign
            // message mutation so authoritative sync restores its normal interaction menu.
            dto.localMessageState = nil
            dto.isHardDeleted = false
        }

        dto.cid = payload.cid?.rawValue ?? channelDTO.cid
        dto.text = payload.text
        if payload.encryptedData == nil, let sequence = payload.canonicalEventSequence { dto.standardEventSequence = String(sequence) }
        if let encryptedData = payload.encryptedData {
            let incomingCiphertext = Data(encryptedData)
            if dto.encryptedData != incomingCiphertext {
                dto.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
            }
            dto.encryptedData = incomingCiphertext
            dto.mlsEpoch = Int64(payload.mlsEpoch ?? 0)
            dto.mlsGroupGeneration = Int64(payload.groupGeneration)
        } else if dto.encryptedData == nil {
            // A partial projection can update presentation metadata without replacing
            // the ciphertext. Its missing MLS fields must not reset the bound epoch.
            dto.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
            dto.mlsEpoch = Int64(payload.mlsEpoch ?? 0)
            dto.mlsGroupGeneration = Int64(payload.groupGeneration)
        }
        if dto.decryptedMessage == nil,
           let ciphertext = dto.encryptedData,
           let existingDecrypt = MessageDecryptDTO.load(messageId: payload.id, context: self),
           existingDecrypt.ciphertextHash == Data(SHA256.hash(data: ciphertext)) {
            existingDecrypt.message = dto
            dto.decryptedMessage = existingDecrypt
            dto.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
            if dto.text.isEmpty {
                dto.text = existingDecrypt.text
            }
        }
        dto.createdAt = payload.createdAt.bridgeDate
        dto.updatedAt = payload.updatedAt.bridgeDate
        // `preview(for:)` can run later in this same Core Data transaction. Waiting for
        // `willSave()` leaves this key nil during that fetch, which makes an older persisted
        // message win over the actual latest message from the channel payload.
        dto.prepareDefaultSortKeyIfNeeded()
        if payload.deletedAt != nil {
            dto.deletedAt = payload.deletedAt?.bridgeDate
        }
        dto.textUpdatedAt = payload.messageTextUpdatedAt?.bridgeDate
        dto.type = payload.type.rawValue
        dto.pollData = try payload.poll.map { try JSONEncoder().encode($0) }
        dto.command = payload.command
        dto.args = payload.args
        if payload.parentId != nil {
            dto.parentMessageId = payload.parentId
        }
        dto.replyCount = Int32(payload.replyCount)

        dto.isSilent = payload.isSilent
        dto.isShadowed = payload.isShadowed

        if currentUser?.user(of: cid.projectId)?.userId == payload.user.id {
            dto.isShadowed = false
        }

        dto.quotedMessageId = payload.quotedMessageId
        dto.forwardCid = payload.forwardChannelId?.rawValue

        if let quotedMessageId = payload.quotedMessageId,
           let quotedMessage = message(id: quotedMessageId) {
            // In case we do not have a fully formed quoted message in the payload,
            // we check for quotedMessageId. This can happen in the case of nested quoted messages.
            dto.quotedMessage = quotedMessage
        } else if let quotedMessage = payload.quotedMessage {
            dto.quotedMessage = try saveMessage(
                payload: quotedMessage,
                channelDTO: channelDTO,
                syncOwnReactions: false,
                cache: cache
            )
        } else {
            dto.quotedMessage = nil
        }

        let user = try saveUser(payload: payload.user, projectId: cid.projectId)
        dto.user = user

        dto.reactionScores = payload.reactionScores.mapKeys { $0.rawValue }
        dto.reactionCounts = payload.reactionCounts.mapKeys { $0.rawValue }

        // If user edited their message to remove mentioned users, we need to get rid of it
        // as backend does
        dto.mentionedUsers = try Set(payload.mentionedUsers.compactMap {
            let user = try self.user(id: $0, projectId: cid.projectId)
            return user
        })
        dto.mentionedUserIds = payload.mentionedUsers
        dto.mentionedAll = payload.mentionedAll

        dto.pinnedAt = payload.pinnedAt?.bridgeDate
        // If user participated in thread, but deleted message later, we need to get rid of it if backends does
        dto.threadParticipants = try NSOrderedSet(
            array: payload.threadParticipants.map { try saveUser(payload: $0, projectId: cid.projectId) }
        )

        if let lastMessageAt = channelDTO.lastMessageAt?.bridgeDate {
            channelDTO.lastMessageAt = max(lastMessageAt, payload.createdAt).bridgeDate
        } else {
            channelDTO.lastMessageAt = payload.createdAt.bridgeDate
        }

        let previousPreviewOwner = dto.previewOfChannel
        dto.channel = channelDTO
        if let previousPreviewOwner, previousPreviewOwner.cid != channelDTO.cid {
            previousPreviewOwner.previewMessage = nil
            if let oldCid = try? ChannelId(cid: previousPreviewOwner.cid) {
                previousPreviewOwner.previewMessage = preview(for: oldCid)
            }
        }

        dto.latestReactions = payload
            .latestReactions
            .compactMap { try? saveReaction(payload: $0, cache: cache) }
            .map(\.id)

        if syncOwnReactions, let userId = currentUser?.user(of: cid.projectId)?.userId {
            dto.ownReactions = payload
                .getReactions(of: userId)
                .compactMap { try? saveReaction(payload: $0, cache: cache) }
                .map(\.id)
        }

        let attachments: Set<AttachmentDTO> = try Set(
            payload.attachments.enumerated().map { index, attachment in
                let id = AttachmentId(cid: cid, messageId: payload.id, index: index)
                let dto = try saveAttachment(payload: attachment, id: id)
                return dto
            }
        )
        let isOwnE2eeAttachmentResponse = payload.attachments.isEmpty
            && payload.encryptedData != nil
            && currentProjectUserId == payload.user.id
        if attachments.isEmpty, isOwnE2eeAttachmentResponse {
            let localAttachments = Set(dto.attachments.filter { $0.localURL != nil }).union(
                AttachmentDTO.loadLocalAttachments(
                    cid: cid,
                    messageId: payload.id,
                    context: self
                )
            )
            if !localAttachments.isEmpty {
                // The authoritative E2EE envelope references opaque attachment IDs while the
                // manifest is inside MLS plaintext. Do not replace the optimistic file-backed
                // relationship with the empty standard `attachments` array from Bellboy.
                localAttachments.forEach {
                    $0.message = dto
                    $0.localState = .uploaded
                }
                dto.attachments = localAttachments
                log.info(
                    "[E2EE_ATTACHMENT] stage=response_persist state=preserved_local_rendering count=\(localAttachments.count)"
                )
            } else {
                dto.attachments = attachments
            }
        } else {
            dto.attachments = attachments
        }

        if let stickerUrl = payload.stickerUrl {
            dto.stickerUrl = stickerUrl
        }

        // Only insert message into Parent's replies if not already present.
        // This in theory would not be needed since replies is a Set, but
        // it will trigger an FRC update, which will cause the message to disappear
        // in the Message List if there is already a message with the same ID.
        if let parentMessageId = payload.parentId,
           let parentMessageDTO = MessageDTO.load(id: parentMessageId, context: self),
           !parentMessageDTO.replies.contains(dto) {
            parentMessageDTO.replies.insert(dto)
        }

        dto.translations = payload.translations?.mapKeys { $0.languageCode }
        dto.originalLanguage = payload.originalLanguage

        if let moderationDetailsPayload = payload.moderationDetails {
            dto.moderationDetails = MessageModerationDetailsDTO.create(
                from: moderationDetailsPayload,
                context: self
            )
        } else {
            dto.moderationDetails = nil
        }
        if let oldTextsPayload = payload.oldTexts {
            dto.oldTexts = Set(oldTextsPayload.map {
                MessageEditHistoryDTO.create(from: $0, messageId: payload.id, context: self)
            })
        } else {
            dto.oldTexts = nil
        }

        // Calculate reads if the message is authored by the current user.
        if payload.user.id == currentUser?.user(of: cid.projectId)?.id {
            dto.reads = Set(
                channelDTO.reads.filter {
                    $0.lastReadAt?.bridgeDate ?? Date() >= payload.createdAt && $0.user.userId != payload.user.id
                }
            )
        }

        // Re-link any previously cached decrypted payload that may have been orphaned
        // when messages were cleared on first-page load (cascade delete removes the
        // MessageDecryptDTO together with its parent MessageDTO). If the new DTO has no
        // decryptedMessage yet but encrypted data is present, look up the orphaned
        // MessageDecryptDTO by message ID and re-attach it.
        if dto.decryptedMessage == nil,
           let existingDecrypt = MessageDecryptDTO.load(messageId: payload.id, context: self) {
            if let encryptedData = dto.encryptedData {
                if existingDecrypt.ciphertextHash == nil
                    || existingDecrypt.ciphertextHash == Data(SHA256.hash(data: encryptedData)) {
                    dto.decryptedMessage = existingDecrypt
                    existingDecrypt.message = dto
                    dto.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
                    if dto.text.isEmpty {
                        dto.text = existingDecrypt.text
                    }
                }
            } else if channelDTO.isE2eeEnabled, dto.type == MessageType.regular.rawValue {
                dto.decryptedMessage = existingDecrypt
                existingDecrypt.message = dto
                dto.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
                if dto.text.isEmpty {
                    dto.text = existingDecrypt.text
                }
            }
        }

        // Refetch channel preview if the current preview has changed.
        //
        // The current message can stop being a valid preview e.g.
        // if it didn't pass moderation and obtained `error` type.
        if payload.id == channelDTO.previewMessage?.id {
            channelDTO.previewMessage = preview(for: cid)
        }
        return dto
    }

    func saveMessages(messagesPayload: MessageListPayload, for cid: ChannelId?, syncOwnReactions: Bool = true) -> [MessageDTO] {
        let cache = messagesPayload.getPayloadToModelIdMappings(context: self)
        return messagesPayload.messages.compactMapLoggingError {
            try saveMessage(payload: $0, for: cid, syncOwnReactions: syncOwnReactions, cache: cache)
        }
    }

    func saveMessage(
        payload: MessagePayload,
        for cid: ChannelId?,
        syncOwnReactions: Bool = true,
        cache: PreWarmedCache?
    ) throws -> MessageDTO {
        guard payload.channel != nil || cid != nil else {
            throw ClientError.MessagePayloadSavingFailure("""
            Either `payload.channel` or `cid` must be provided to sucessfuly save the message payload.
            - `payload.channel` value: \(String(describing: payload.channel))
            - `cid` value: \(String(describing: cid))
            """)
        }

        if let cid = cid, let payloadCid = payload.channel?.cid {
            log.assert(cid == payloadCid, "`cid` provided is different from the `payload.channel.cid`.")
        }

        var channelDTO: ChannelDTO?

        if let channelPayload = payload.channel {
            channelDTO = try saveChannel(payload: channelPayload, query: nil, cache: cache)
        } else if let cid = cid {
            channelDTO = ChannelDTO.load(cid: cid, context: self)
        } else {
            let description = "Should never happen because either `cid` or `payload.channel` should be present."
            log.assertionFailure(description)
            throw ClientError.MessagePayloadSavingFailure(description)
        }

        guard let channel = channelDTO else {
            let description = "Should never happen, a channel should have been fetched."
            log.assertionFailure(description)
            throw ClientError.MessagePayloadSavingFailure(description)
        }

        return try saveMessage(payload: payload, channelDTO: channel, syncOwnReactions: syncOwnReactions, cache: cache)
    }

    func saveMessage(payload: MessagePayload, for query: MessageSearchQuery, cache: PreWarmedCache?) throws -> MessageDTO {
        let messageDTO = try saveMessage(payload: payload, for: nil, cache: cache)
        messageDTO.searches.insert(saveQuery(query: query))
        return messageDTO
    }

    func message(id: MessageId) -> MessageDTO? { .load(id: id, context: self) }

    func messageExists(id: MessageId) -> Bool {
        let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
        request.predicate = NSPredicate(format: "id == %@", id)
        do {
            let count = try count(for: request)
            return count != 0
        } catch {
            return false
        }
    }

    func delete(message: MessageDTO) {
        delete(message)
    }

    /// Adds the reaction for the current user to the message with id `messageId`
    ///
    /// Notes:
    /// - The reaction is added to the database and it updates the message `reactionScores` property
    /// - This method will throw if there is no current user set
    /// - If the message is not found, there will be no side effect and the method will return `nil`
    /// - If a reaction for the same user, type and message exists
    func addReaction(
        to messageId: MessageId,
        type: MessageReactionType,
        localState: LocalReactionState?
    ) throws -> MessageReactionDTO {
        guard let message = MessageDTO.load(id: messageId, context: self) else {
            throw ClientError.MessageDoesNotExist(messageId: messageId)
        }

        guard let cid = message.cid,
              let channelId = try? ChannelId(cid: cid),
              let currentUserDTO = currentUser,
              let user = currentUserDTO.user(of: channelId.projectId) else {
                throw ClientError.CurrentUserDoesNotExist()
        }

        let dto = MessageReactionDTO.loadOrCreate(
            message: message,
            type: type,
            user: user,
            context: self,
            cache: nil
        )

        // make sure we update the reactionScores for the message in a way that works for new or updated reactions
        let scoreDiff = 1 - dto.score
        let newScore = max(0, message.reactionScores[type.rawValue] ?? Int(dto.score) + Int(scoreDiff))
        message.reactionScores[type.rawValue] = newScore

        // Update reaction counts
        if let reactionCount = message.reactionCounts[type.rawValue] {
            message.reactionCounts[type.rawValue] = reactionCount + 1
        } else {
            message.reactionCounts[type.rawValue] = 1
        }

        dto.score = 1
        dto.localState = localState

        let reactionId = dto.id

        if !message.latestReactions.contains(reactionId) {
            message.latestReactions.append(reactionId)
        }

        if !message.ownReactions.contains(reactionId) {
            message.ownReactions.append(reactionId)
        }

        return dto
    }

    /// Removes the reaction for the current user to the message with id `messageId`
    ///
    /// Notes:
    /// - The reaction is *not* removed from the database
    /// - This method will throw if there is no current user set
    /// - If the message is not found, there will be no side effect and the method will return `nil`
    /// - If there is no reaction found in the database, this method returns `nil`
    func removeReaction(from messageId: MessageId, type: MessageReactionType, on version: String?) throws -> MessageReactionDTO? {
        guard let message = MessageDTO.load(id: messageId, context: self) else {
            throw ClientError.MessageDoesNotExist(messageId: messageId)
        }


        guard let cid = message.cid,
              let channelId = try? ChannelId(cid: cid),
              let currentUserDTO = currentUser,
              let user = currentUserDTO.user(of: channelId.projectId) else {
            throw ClientError.CurrentUserDoesNotExist()
        }

        guard let reaction = MessageReactionDTO
            .load(userId: user.userId, messageId: messageId, type: type, context: self) else {
            return nil
        }

        // if the reaction on the database does not match the version, do nothing
        guard version == nil || version == reaction.version else {
            return nil
        }

        message.latestReactions = message.latestReactions.filter { $0 != reaction.id }
        message.ownReactions = message.ownReactions.filter { $0 != reaction.id }

        guard let reactionScore = message.reactionScores.removeValue(forKey: type.rawValue), reactionScore > 1 else {
            return reaction
        }

        message.reactionScores[type.rawValue] = max(reactionScore - Int(reaction.score), 0)
        return reaction
    }

    func preview(for cid: ChannelId) -> MessageDTO? {
        MessageDTO.preview(for: cid.rawValue, context: self)
    }

    func saveMessageSearch(payload: MessageSearchResultsPayload, for query: MessageSearchQuery) -> [MessageDTO] {
        let cache = payload.getPayloadToModelIdMappings(context: self)
        return payload.results.compactMapLoggingError {
            try saveMessage(payload: $0.message, for: query, cache: cache)
        }
    }

    /// Changes the state to `.pendingSend` for all messages in `.sending` state. This method is expected to be used at the beginning of the session
    /// or after network reconnection to avoid those from being stuck there in limbo.
    /// Messages can get stuck in `.sending` state if the network request fails offline, or the app is backgrounded or killed.
    func rescueMessagesStuckInSending(excludingMessageIds: Set<MessageId> = []) {
        // Restart messages in sending state.
        let messages = MessageDTO.loadSendingMessages(context: self)
        messages.forEach {
            if excludingMessageIds.contains($0.id) {
                return
            }
            if $0.localMessageState == .sendingAfterE2eeEpochStale {
                $0.localMessageState = .pendingSendAfterE2eeEpochStale
                return
            }
            // Both E2EE and non-E2EE messages persist their exact message ID in Core Data;
            // requeuing preserves offline-created messages (including DM) instead of deleting them.
            $0.localMessageState = .pendingSend
        }

        // E2EE edits also persist their exact ciphertext/epoch before entering `.syncing`.
        // A process death makes the HTTP outcome unknown, so replay that same intent instead
        // of encrypting the edited plaintext again and advancing the sender ratchet twice.
        let syncingEdits = MessageDTO.loadSyncingMessages(context: self)
        syncingEdits.forEach {
            if $0.localMessageState == .syncingAfterE2eeEpochStale {
                $0.localMessageState = .pendingSyncAfterE2eeEpochStale
                return
            }
            if $0.encryptedData != nil {
                $0.localMessageState = .pendingSync
            } else {
                $0.localMessageState = .syncingFailed
            }
        }

        // Restart attachments that were in progress before the app was killed.
        let attachments = AttachmentDTO.loadInProgressAttachments(context: self)
        attachments.forEach {
            $0.localState = .pendingUpload
        }
    }
}

extension MessageDTO {
    /// Snapshots the current state of `MessageDTO` and returns an immutable model object from it.
    func asModel() throws -> ChatMessage { try .init(fromDTO: self, depth: 0) }

    /// Snapshots the current state of `MessageDTO` and returns an immutable model object from it if the dependency depth
    /// limit has not been reached
    func relationshipAsModel(depth: Int) throws -> ChatMessage? {
        do {
            return try ChatMessage(fromDTO: self, depth: depth + 1)
        } catch {
            if error is RecursionLimitError { return nil }
            throw error
        }
    }

    /// Snapshots the current state of `MessageDTO` and returns its representation for the use in API calls.
    func asRequestBody() -> MessageRequestBody {

        let uploadedAttachments: [MessageAttachmentPayload] = attachments
            .filter { $0.localState == .uploaded || $0.localState == nil }
            .sorted { ($0.attachmentID?.index ?? 0) < ($1.attachmentID?.index ?? 0) }
            .compactMap { $0.asRequestPayload() }

        let authenticatedMetadata = (try? decryptedMessage?.asPayload())?
            .authenticatedMetadata

        return .init(
            id: id,
            user: user.asRequestBody(),
            text: text,
            encryptedData: encryptedData?.uint8Array,
            mslEpoch: encryptedData == nil ? nil : Int(mlsEpoch),
            groupGeneration: encryptedData == nil ? nil : Int(mlsGroupGeneration),
            oldTexts: Array(oldTexts?.map { MessageEditHistoryPayload(text: $0.text, createdAt: $0.createdAt) } ?? []),
            command: command,
            args: args,
            parentId: parentMessageId,
            isSilent: isSilent,
            quotedMessageId: quotedMessage?.id,
            attachments: uploadedAttachments,
            stickerUrl: stickerUrl,
            mentionedUserIds: mentionedUserIds,
            mentionedAll: mentionedAll,
            // `forwardCid` historically defaults to `""` in the Core Data model. The request
            // model canonicalizes that legacy sentinel to nil so non-forward attachment sends do
            // not emit `forward_cid` and trigger Bellboy's forward validation.
            forwardCid: encryptedData == nil ? forwardCid : authenticatedMetadata?.forwardCid,
            forwardMessageId: authenticatedMetadata?.forwardMessageId,
            forwardParentCid: authenticatedMetadata?.forwardParentCid,
            e2eeAttachmentIds: authenticatedMetadata?.attachmentIds ?? []
        )
    }

    /// The message has been successfully sent to the server.
    func markMessageAsSent() {
        locallyCreatedAt = nil
        localMessageState = nil
    }

    /// The message failed to be sent to the server.
    func markMessageAsFailed() {
        localMessageState = .sendingFailed
    }
}

private extension ChatMessage {
    init(fromDTO dto: MessageDTO, depth: Int) throws {
        guard ErmisRuntimeCheck.canFetchRelationship(currentDepth: depth) else {
            throw RecursionLimitError()
        }
        guard let context = dto.managedObjectContext else {
            throw InvalidModel(dto)
        }

        guard dto.user != nil else {
            throw InvalidModel(dto)
        }

        id = dto.id
        cid = try? dto.cid.map { try ChannelId(cid: $0) }
        text = dto.text
        encryptedData = dto.encryptedData
        persistedE2eeTerminalState = dto.e2eeTerminalState
        if let ciphertext = dto.encryptedData, let routeCid = dto.cid,
           let coordinator = dto.managedObjectContext?.persistentStoreCoordinator {
            encryptedMessageStateStore = coordinator.encryptedMessageStates
            encryptedMessageStateKey = .init(cid: routeCid, id: dto.id, ciphertext: ciphertext)
        }
        mlsEpoch = Int(dto.mlsEpoch)
        mlsGroupGeneration = Int(dto.mlsGroupGeneration)
        type = MessageType(rawValue: dto.type) ?? .regular
        poll = dto.pollData.flatMap { try? JSONDecoder().decode(Poll.self, from: $0) }
        let captionPayload = dto.e2eeCaptionEditData.flatMap { try? E2eeCaptionEditSnapshot.decode($0).authenticatedPayload }
            ?? (try? dto.decryptedMessage?.asPayload())
        oldTexts = captionPayload?.oldTexts?.map { MessageEditHistory(text: $0.text, createdAt: $0.createdAt) }
            ?? (dto.encryptedData == nil ? dto.oldTexts?.map { $0.asModel() } : nil)
        stickerUrl = dto.stickerUrl
        command = dto.command
        createdAt = dto.createdAt.bridgeDate
        locallyCreatedAt = dto.locallyCreatedAt?.bridgeDate
        updatedAt = dto.updatedAt.bridgeDate
        deletedAt = dto.deletedAt?.bridgeDate
        arguments = dto.args
        parentMessageId = dto.parentMessageId
        replyCount = Int(dto.replyCount)
        quotedMessageId = dto.quotedMessageId
        if let forwardCid = dto.encryptedData == nil ? dto.forwardCid : (try? dto.decryptedMessage?.asPayload())?.authenticatedMetadata?.forwardCid {
            forwardChannelId = try? ChannelId(cid: forwardCid)
        }
        isBounced = dto.isBounced
        isSilent = dto.isSilent
        isShadowed = dto.isShadowed
        reactionScores = dto.reactionScores.mapKeys { MessageReactionType(rawValue: $0) }
        reactionCounts = dto.reactionCounts.mapKeys { MessageReactionType(rawValue: $0) }
        translations = dto.translations?.mapKeys { TranslationLanguage(languageCode: $0) }
        originalLanguage = dto.originalLanguage.map(TranslationLanguage.init)
        moderationDetails = dto.moderationDetails.map {
            MessageModerationDetails(
                originalText: $0.originalText,
                action: MessageModerationAction(rawValue: $0.action)
            )
        }
        if let pending = dto.e2eeCaptionEditData, dto.localMessageState != nil {
            decryptedMessage = try E2eeCaptionEditSnapshot.decode(pending).authenticatedPayload
        } else {
            decryptedMessage = try? dto.decryptedMessage?.asPayload()
        }
        // If decrypted content is available, override the encrypted placeholders so callers
        // never need to check decryptedMessage separately for display.
        if let payload = decryptedMessage {
            text = payload.text
            stickerUrl = payload.stickerUrl
        }
        textUpdatedAt = dto.textUpdatedAt?.bridgeDate
        mentionedAll = dto.mentionedAll
        pinnedAt = dto.pinnedAt?.bridgeDate
        localState = dto.localMessageState
        isFlaggedByCurrentUser = dto.flaggedBy != nil

        if let currentUser = context.currentUser,
           let user = currentUser.user(of: cid?.projectId ?? "") {
            isSentByCurrentUser = user.id == dto.user.id
            $_currentUserReactions = ({
                Set(
                    MessageReactionDTO
                        .loadReactions(ids: dto.ownReactions, context: context)
                        .compactMap { try? $0.asModel() }
                )
            }, dto.managedObjectContext)
            $_currentUserReactionsCount = ({ dto.ownReactions.count }, dto.managedObjectContext)
        } else {
            isSentByCurrentUser = false
            $_currentUserReactions = ({ [] }, nil)
            $_currentUserReactionsCount = ({ 0 }, nil)
        }

        $_latestReactions = ({
            Set(
                MessageReactionDTO
                    .loadReactions(ids: dto.latestReactions, context: context)
                    .compactMap { try? $0.asModel() }
            )
        }, dto.managedObjectContext)

        $_threadParticipantsCount = ({ dto.threadParticipants.count }, nil)
        if dto.threadParticipants.array.isEmpty {
            $_threadParticipants = ({ [] }, nil)
        } else {
            $_threadParticipants = (
                {
                    let threadParticipants = dto.threadParticipants.array as? [UserDTO] ?? []
                    return threadParticipants.compactMap { try? $0.asModel() }
                },
                dto.managedObjectContext
            )
        }

        $_mentionedUsers = ({
            guard dto.isValid else { return [] }
            return Set(dto.mentionedUsers.compactMap { try? $0.asModel() })
        }, dto.managedObjectContext)

        let user = try dto.user.asModel()
        $_author = ({ user }, nil)
        if let decryptedPayload = decryptedMessage, !decryptedPayload.attachments.isEmpty, let cid {
            let messageId = dto.id
            let decryptedAttachments = decryptedPayload.attachments.enumerated().compactMap { index, attachment -> AnyMessageAttachment? in
                // Encode only the RawJSON payload, matching what AttachmentDTO.saveAttachment stores in `data`.
                guard let data = try? JSONEncoder.default.encode(attachment.payload) else { return nil }
                let attachmentId = AttachmentId(
                    cid: cid,
                    messageId: messageId,
                    index: index
                )
                return AnyMessageAttachment(id: attachmentId, type: attachment.type, payload: data, thumbnailData: nil, uploadingState: nil)
            }
            $_attachments = ({ decryptedAttachments }, nil)
        } else if let decryptedPayload = decryptedMessage,
                  !decryptedPayload.e2eeAttachments.isEmpty,
                  let cid {
            let messageId = dto.id
            let e2eeAttachments = decryptedPayload.e2eeAttachments.enumerated().compactMap {
                index,
                manifest -> AnyMessageAttachment? in
                let previewAssetId = manifest.assets.first(where: { $0.kind == .preview })?.assetId
                let cachedPreview = previewAssetId.flatMap(E2eeAttachmentPreviewCache.shared.value(for:))
                guard let renderable = try? E2eeAttachmentReceiveCoordinator.renderablePayload(
                    for: manifest,
                    previewGeneration: cachedPreview?.generation
                ) else { return nil }
                return AnyMessageAttachment(
                    id: AttachmentId(cid: cid, messageId: messageId, index: index),
                    type: renderable.type,
                    payload: renderable.data,
                    thumbnailData: cachedPreview?.data,
                    uploadingState: nil
                )
            }
            // The encrypted manifest is the authoritative attachment projection. Build directly
            // from it so WebSocket and scope_sync can render even when preview download completes
            // before the standard MessageDTO exists, or while its AttachmentDTO is still being
            // materialized asynchronously.
            $_attachments = ({ e2eeAttachments }, nil)
        } else if dto.encryptedData != nil && dto.localMessageState == nil {
            // Encrypted received rows must project attachments from proven decoded
            // payload, never from an old/envelope AttachmentDTO fallback.
            $_attachments = ({ [] }, nil)
        } else {
            $_attachments = ({
                dto.attachments
                    .compactMap { $0.asAnyModel() }
                    .sorted { $0.id.index < $1.id.index }
            }, dto.managedObjectContext)
        }

        if dto.replies.isEmpty {
            $_latestReplies = ({ [] }, nil)
        } else {
            $_latestReplies = ({
                MessageDTO
                    .loadReplies(for: dto.id, limit: 5, context: context)
                    .compactMap { try? ChatMessage(fromDTO: $0, depth: depth) }
            }, dto.managedObjectContext)
        }

        $_quotedMessage = ({ try? dto.quotedMessage?.relationshipAsModel(depth: depth) }, dto.managedObjectContext)

        let readBy = {
            Set(dto.reads.compactMap { try? $0.user.asModel() })
        }

        $_readBy = (readBy, dto.managedObjectContext)
        $_readByCount = ({ dto.reads.count }, dto.managedObjectContext)
    }
}

extension ClientError {
    class CurrentUserDoesNotExist: ClientError {
        override var localizedDescription: String {
            "There is no `CurrentUserDTO` instance in the DB."
                + "Make sure to call `client.currentUserController.reloadUserIfNeeded()`"
        }
    }

    class MessagePayloadSavingFailure: ClientError {}

    class ChannelDoesNotExist: ClientError {
        init(cid: ChannelId) {
            super.init("There is no `ChannelDTO` instance in the DB matching cid: \(cid).")
        }
    }
}
