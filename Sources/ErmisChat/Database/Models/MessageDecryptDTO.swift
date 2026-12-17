//
// Copyright 2025 Ermis Inc.
//

import CoreData
import Foundation
import CryptoKit

/// A CoreData entity that caches the decrypted content of an encrypted message.
/// Linked one-to-one with `MessageDTO` via the `decryptedMessage` relationship.
@objc(MessageDecryptDTO)
class MessageDecryptDTO: NSManagedObject {
    /// The message ID this decrypted cache belongs to (mirrors `MessageDTO.id`).
    @NSManaged var messageId: String
    /// The decrypted plain-text content of the message.
    @NSManaged var text: String
    /// The decrypted sticker URL, if any.
    @NSManaged var stickerUrl: URL?
    /// JSON-encoded `E2eCachedAttachments` envelope after decryption. Older rows can still hold a
    /// direct `[MessageAttachmentPayload]` and are migrated lazily when next written.
    @NSManaged var attachmentsData: Data?
    /// SHA-256 of the exact MLS ciphertext that produced this plaintext cache.
    @NSManaged var ciphertextHash: Data?

    // MARK: - Relationship

    /// The parent message this decrypted cache belongs to.
    @NSManaged var message: MessageDTO?
}

// MARK: - Loading

extension MessageDecryptDTO {
    /// Fetches an existing `MessageDecryptDTO` for the given message ID, or returns `nil`.
    static func load(messageId: String, context: NSManagedObjectContext) -> MessageDecryptDTO? {
        let request = NSFetchRequest<MessageDecryptDTO>(entityName: MessageDecryptDTO.entityName)
        request.predicate = NSPredicate(format: "messageId == %@", messageId)
        request.fetchLimit = 1
        return try? context.fetch(request).first
    }

    /// Fetches decrypted message caches in a single Core Data query.
    ///
    /// Channel Info pages can contain up to 100 attachment projections. Loading them one by one
    /// would turn a single paginated API response into `O(pageSize)` local database round trips.
    static func load(messageIds: Set<String>, context: NSManagedObjectContext) throws -> [String: MessageDecryptDTO] {
        guard !messageIds.isEmpty else { return [:] }
        let request = NSFetchRequest<MessageDecryptDTO>(entityName: MessageDecryptDTO.entityName)
        request.predicate = NSPredicate(format: "messageId IN %@", Array(messageIds))
        return try context.fetch(request).reduce(into: [:]) { result, dto in
            result[dto.messageId] = dto
        }
    }

    /// Fetches an existing `MessageDecryptDTO` for the given message ID, or creates a new one.
    static func loadOrCreate(messageId: String, context: NSManagedObjectContext) -> MessageDecryptDTO {
        if let existing = load(messageId: messageId, context: context) {
            return existing
        }
        let new = NSEntityDescription.insertNewObject(
            forEntityName: MessageDecryptDTO.entityName,
            into: context
        ) as! MessageDecryptDTO
        new.messageId = messageId
        return new
    }
}

// MARK: - Saving from E2ePayload

extension DatabaseSession {
    /// Must be called inside the transaction that publishes archive plaintext.
    func canPublishArchivedCiphertext(messageId: String, ciphertext: Data, cid: String) -> Bool {
        guard let current = message(id: messageId) else { return true }
        return current.deletedAt == nil && !current.isHardDeleted && current.type != "deleted"
            && current.cid == cid && current.encryptedData == ciphertext
    }
}

extension NSManagedObjectContext: E2eDatabaseSession {
    /// Creates or updates a `MessageDecryptDTO` from a decrypted `E2ePayload`.
    ///
    /// - Parameters:
    ///   - payload: The decrypted E2E payload.
    ///   - messageId: The ID of the parent message.
    /// - Returns: The saved `MessageDecryptDTO`.
    @discardableResult
    func saveMessageDecrypt(
        payload: E2ePayload,
        messageId: String,
        ciphertextHash: Data?
    ) throws -> MessageDecryptDTO {
        try saveMessageDecrypt(
            payload: payload,
            messageId: messageId,
            ciphertextHash: ciphertextHash,
            prefetchedMessages: nil,
            prefetchedDecrypts: nil,
            promotePreview: true
        )
    }

    /// Creates or updates a `MessageDecryptDTO` from a decrypted `E2ePayload`, optionally reusing
    /// bulk-prefetched `MessageDTO` / `MessageDecryptDTO` maps to eliminate per-item Core Data fetches.
    @discardableResult
    func saveMessageDecrypt(
        payload: E2ePayload,
        messageId: String,
        ciphertextHash: Data?,
        prefetchedMessages: [String: MessageDTO]?,
        prefetchedDecrypts: [String: MessageDecryptDTO]?,
        promotePreview: Bool = true
    ) throws -> MessageDecryptDTO {
        let parent: MessageDTO?
        if let prefetchedMessages {
            parent = prefetchedMessages[messageId]
        } else {
            parent = message(id: messageId)
        }
        let currentHash = parent?.encryptedData.map { Data(SHA256.hash(data: $0)) }
        if let ciphertextHash {
            guard parent?.deletedAt == nil, parent?.isHardDeleted != true, parent?.type != "deleted",
                  currentHash == nil || currentHash == ciphertextHash else {
                throw E2eCachedAttachmentsError.staleCiphertext
            }
        }
        let dto: MessageDecryptDTO
        if let prefetchedDecrypts {
            if let existing = prefetchedDecrypts[messageId] {
                dto = existing
            } else {
                let inserted = NSEntityDescription.insertNewObject(
                    forEntityName: MessageDecryptDTO.entityName,
                    into: self
                ) as! MessageDecryptDTO
                inserted.messageId = messageId
                dto = inserted
            }
        } else {
            dto = MessageDecryptDTO.loadOrCreate(messageId: messageId, context: self)
        }
        // Draft/intent staging can be unbound; it cannot replace a proof for the
        // current durable ciphertext. A new ciphertext is still allowed to stage.
        if ciphertextHash == nil, let savedHash = dto.ciphertextHash, savedHash == currentHash {
            return dto
        }
        dto.text = payload.text
        dto.stickerUrl = payload.stickerUrl
        dto.ciphertextHash = ciphertextHash

        if !payload.attachments.isEmpty ||
            !payload.e2eeAttachments.isEmpty ||
            payload.authenticatedMetadata != nil || payload.oldTexts != nil {
            dto.attachmentsData = try JSONEncoder.default.encode(
                E2eCachedAttachments(
                    legacy: payload.attachments,
                    e2ee: payload.e2eeAttachments,
                    authenticatedMetadata: payload.authenticatedMetadata,
                    oldTexts: payload.oldTexts
                )
            )
        } else {
            dto.attachmentsData = nil
        }

        // Link to the parent MessageDTO, materialize plaintext, clear any prior Option A terminal
        // marker, and promote channel preview in the SAME Core Data transaction so FRC emits a
        // single plaintext `.insert` for both timeline and channel list.
        if let parent {
            if parent.decryptedMessage !== dto {
                parent.decryptedMessage = dto
            }
            if dto.message !== parent {
                dto.message = parent
            }
            parent.text = payload.text
            if let stickerUrl = payload.stickerUrl {
                parent.stickerUrl = stickerUrl
            }
            if parent.e2eeTerminalStateRaw != E2eeMessageTerminalState.normal.rawValue {
                parent.e2eeTerminalStateRaw = E2eeMessageTerminalState.normal.rawValue
            }
            parent.prepareDefaultSortKeyIfNeeded()
            if promotePreview {
                promoteChannelPreviewIfNewer(parent)
            }
        }

        return dto
    }

    /// Promotes `message` to `channel.previewMessage` inside the current Core Data transaction
    /// when `message` is preview-eligible and newer than (or replaces an ineligible) current preview.
    func promoteChannelPreviewIfNewer(_ message: MessageDTO) {
        guard let channel = message.channel, !channel.isDeleted else { return }
        guard MessageDTO.isEligibleChannelPreview(message, cid: channel.cid, context: self) else { return }

        let candidateDate = (message.locallyCreatedAt ?? message.createdAt).bridgeDate
        let shouldPromote: Bool
        if let currentPreview = channel.previewMessage,
           !currentPreview.isDeleted,
           currentPreview.channel?.cid == channel.cid,
           currentPreview.cid == nil || currentPreview.cid == channel.cid,
           MessageDTO.isEligibleChannelPreview(currentPreview, cid: channel.cid, context: self) {
            let currentDate = (currentPreview.locallyCreatedAt ?? currentPreview.createdAt).bridgeDate
            shouldPromote = candidateDate > currentDate
                || (candidateDate == currentDate && currentPreview.id == message.id)
        } else {
            shouldPromote = true
        }

        guard shouldPromote else { return }
        channel.previewMessage = message
        if let lastMessageAt = channel.lastMessageAt?.bridgeDate {
            if candidateDate > lastMessageAt {
                channel.lastMessageAt = candidateDate.bridgeDate
            }
        } else {
            channel.lastMessageAt = candidateDate.bridgeDate
        }
    }

    // MARK: - Pending Remove Member

    @discardableResult
    func savePendingRemoveMember(userId: String, channelCid: String) -> PendingRemoveMemberDTO {
        PendingRemoveMemberDTO.createOrLoad(userId: userId, channelCid: channelCid, context: self)
    }

    func loadPendingRemoveMemberUserIds(channelCid: String) -> [String] {
        PendingRemoveMemberDTO.loadAll(channelCid: channelCid, context: self).map(\.userId)
    }

    func deletePendingRemoveMember(userId: String, channelCid: String) {
        guard let dto = PendingRemoveMemberDTO.load(userId: userId, channelCid: channelCid, context: self) else { return }
        delete(dto)
    }

    func deletePendingRemoveMembers(userIds: [String], channelCid: String) {
        for userId in userIds {
            deletePendingRemoveMember(userId: userId, channelCid: channelCid)
        }
    }
}

// MARK: - Model conversion

extension MessageDecryptDTO {
    /// Reconstructs the `E2ePayload` from the cached decrypted data.
    func asPayload() throws -> E2ePayload {
        if let savedHash = ciphertextHash, let current = message?.encryptedData,
           savedHash != Data(SHA256.hash(data: current)) {
            throw E2eCachedAttachmentsError.staleCiphertext
        }
        if message?.encryptedData != nil, ciphertextHash == nil, message?.localMessageState == nil {
            // Received legacy cache without ciphertext proof is content-only. Local
            // pending intents remain readable so the sender can build canonical AAD.
            return E2ePayload(text: text, attachments: [], stickerUrl: nil)
        }
        var cachedAttachments = E2eCachedAttachments()
        if let data = attachmentsData {
            cachedAttachments = try E2eCachedAttachments.decodeCompatible(from: data)
        }
        if !cachedAttachments.e2ee.isEmpty {
            guard let metadata = cachedAttachments.authenticatedMetadata else {
                return E2ePayload(text: text, attachments: [], stickerUrl: stickerUrl)
            }
            try cachedAttachments.e2ee.verifyCanonicalAttachmentIds(metadata.attachmentIds)
        }
        return E2ePayload(
            text: text,
            attachments: cachedAttachments.legacy,
            e2eeAttachments: cachedAttachments.e2ee,
            stickerUrl: stickerUrl,
            authenticatedMetadata: cachedAttachments.authenticatedMetadata,
            oldTexts: cachedAttachments.oldTexts
        )
    }
}

/// Versioned cache envelope for both attachment lanes. Keeping this inside the existing binary
/// Core Data attribute avoids a schema migration while retaining read compatibility with rows
/// written by pre-M2 SDK versions.
struct E2eCachedAttachments: Codable, Equatable {
    static let currentVersion = 2

    let version: Int
    let legacy: [MessageAttachmentPayload]
    let e2ee: [E2eeAttachmentManifestV1]
    let authenticatedMetadata: E2eeAuthenticatedMessageMetadata?
    let oldTexts: [MessageEditHistoryPayload]?

    init(
        version: Int = currentVersion,
        legacy: [MessageAttachmentPayload] = [],
        e2ee: [E2eeAttachmentManifestV1] = [],
        authenticatedMetadata: E2eeAuthenticatedMessageMetadata? = nil,
        oldTexts: [MessageEditHistoryPayload]? = nil
    ) {
        self.version = version
        self.legacy = legacy
        self.e2ee = e2ee
        self.authenticatedMetadata = authenticatedMetadata
        self.oldTexts = oldTexts
    }

    static func decodeCompatible(from data: Data) throws -> Self {
        let decoder = JSONDecoder.default
        if let envelope = try? decoder.decode(Self.self, from: data) {
            guard envelope.version == 1 || envelope.version == currentVersion else {
                throw E2eCachedAttachmentsError.unsupportedVersion(envelope.version)
            }
            guard envelope.legacy.isEmpty || envelope.e2ee.isEmpty else {
                throw E2ePayloadCodingError.mixedAttachmentLanes
            }
            return envelope
        }
        if let legacy = try? decoder.decode([MessageAttachmentPayload].self, from: data) {
            return Self(legacy: legacy)
        }
        // Accept the short-lived direct-manifest representation if an intermediate local build
        // wrote it before the versioned envelope landed.
        if let e2ee = try? decoder.decode([E2eeAttachmentManifestV1].self, from: data) {
            return Self(e2ee: e2ee)
        }
        throw E2eCachedAttachmentsError.invalidPayload
    }
}

enum E2eCachedAttachmentsError: Error, Equatable {
    case unsupportedVersion(Int)
    case invalidPayload
    case staleCiphertext
}
