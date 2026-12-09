//
// Copyright 2026 Ermis Inc.
//

import CoreData
@testable import ErmisChat
@testable import ErmisChatUI
import Foundation
import UIKit
import XCTest

@MainActor
final class Attachment50LimitAndMediaGridTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Attachment50LimitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    func testErmisClientConfigDefaultsMaxAttachmentsTo50AndAllowsOverride() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://chat.example.test"))
        var config = ErmisClientConfig(
            apiKeyString: "limit-test",
            endpointEnviroment: EndpointEnviroment(baseURL: baseURL)
        )
        XCTAssertEqual(config.maxAttachmentsPerMessage, 50)

        config.maxAttachmentsPerMessage = 25
        XCTAssertEqual(config.maxAttachmentsPerMessage, 25)
    }

    func testComposerAttachmentCountPolicyAcrossMultiPickAnd51stRejection() throws {
        XCTAssertEqual(ComposerAttachmentCountPolicy.defaultMaxAttachmentsPerMessage, 50)
        XCTAssertEqual(ComposerAttachmentCountPolicy.remainingSlots(existingCount: 0, maxAttachments: 50), 50)
        XCTAssertEqual(ComposerAttachmentCountPolicy.remainingSlots(existingCount: 30, maxAttachments: 50), 20)
        XCTAssertEqual(ComposerAttachmentCountPolicy.remainingSlots(existingCount: 50, maxAttachments: 50), 0)
        XCTAssertEqual(ComposerAttachmentCountPolicy.remainingSlots(existingCount: 55, maxAttachments: 50), 0)

        XCTAssertTrue(ComposerAttachmentCountPolicy.canAccept(existingCount: 0, incomingCount: 50, maxAttachments: 50))
        XCTAssertTrue(ComposerAttachmentCountPolicy.canAccept(existingCount: 30, incomingCount: 20, maxAttachments: 50))
        XCTAssertFalse(ComposerAttachmentCountPolicy.canAccept(existingCount: 30, incomingCount: 21, maxAttachments: 50))
        XCTAssertFalse(ComposerAttachmentCountPolicy.canAccept(existingCount: 50, incomingCount: 1, maxAttachments: 50))

        // Link preview attachments must not count against the 50 user-attachment cap.
        let sampleFile = directory.appendingPathComponent("sample.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: sampleFile)
        var payloads: [AnyAttachmentPayload] = try (0..<50).map { _ in
            try AnyAttachmentPayload(localFileURL: sampleFile, attachmentType: .image)
        }
        let linkPayload = LinkAttachmentPayload(
            originalURL: try XCTUnwrap(URL(string: "https://example.test")),
            title: "Example"
        )
        payloads.append(AnyAttachmentPayload(payload: linkPayload))
        XCTAssertEqual(ComposerAttachmentCountPolicy.userAttachmentCount(in: payloads), 50)
    }

    func testLocalizedMaxCountExceededMessageExists() {
        let message = L10n.Attachment.maxCountExceededFormat(50)
        XCTAssertNotEqual(message, "attachment.max-count-exceeded-format")
        XCTAssertTrue(message.contains("50"), "Expected localized limit message to include 50, got: \(message)")
    }

    func testE2eePreparationCoordinatorRejects51BeforeInitAndHonorsConfiguredCap() throws {
        let baseURL = try XCTUnwrap(URL(string: "https://chat.example.test"))
        let descriptor = E2eeBackgroundSessionDescriptor(
            bundleIdentifier: "network.ermis.tests.\(UUID().uuidString)",
            endpoint: baseURL,
            applicationGroupIdentifier: nil
        )
        let transferCoordinator = E2eeBackgroundTransferCoordinator(
            descriptor: descriptor,
            rootURL: directory,
            applicationGroupIdentifier: nil,
            sessionConfigurationBuilder: { _, _ in .ephemeral }
        )
        let spyInit = CountingE2eeInitializer()
        let coordinator = E2eeAttachmentPreparationCoordinator(
            transferCoordinator: transferCoordinator,
            initializingClient: spyInit,
            maxAttachmentsPerMessage: 50
        )

        let sourceURL = directory.appendingPathComponent("photo.jpg")
        try Data(repeating: 0xAB, count: 64).write(to: sourceURL)
        let fiftyOneInputs = (0..<51).map { index in
            E2eeAttachmentPreparationInput(
                sourceURL: sourceURL,
                title: "photo_\(index).jpg",
                mimeType: "image/jpeg",
                display: [:],
                generatesImagePreview: false
            )
        }

        let rejected = expectation(description: "51 attachments rejected")
        coordinator.prepareAndSchedule(
            accountId: "alice",
            messageId: UUID().uuidString,
            cid: "team:proj:cap50",
            attachments: fiftyOneInputs
        ) { result in
            switch result {
            case .success:
                XCTFail("Expected 51 attachments to fail count validation")
            case .failure(let error):
                XCTAssertEqual(error as? E2eeAttachmentPreparationError, .invalidAttachmentCount)
            }
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 5)
        XCTAssertEqual(spyInit.callCount, 0, "51st attachment must be rejected before any Bellboy init call")

        // Verify lowered custom cap (10) rejects 11 with 0 init calls.
        let strictCoordinator = E2eeAttachmentPreparationCoordinator(
            transferCoordinator: transferCoordinator,
            initializingClient: spyInit,
            maxAttachmentsPerMessage: 10
        )
        let rejectedStrict = expectation(description: "11 attachments rejected under cap 10")
        strictCoordinator.prepareAndSchedule(
            accountId: "alice",
            messageId: UUID().uuidString,
            cid: "team:proj:cap10",
            attachments: Array(fiftyOneInputs.prefix(11))
        ) { result in
            switch result {
            case .success:
                XCTFail("Expected 11 attachments to fail cap 10")
            case .failure(let error):
                XCTAssertEqual(error as? E2eeAttachmentPreparationError, .invalidAttachmentCount)
            }
            rejectedStrict.fulfill()
        }
        wait(for: [rejectedStrict], timeout: 5)
        XCTAssertEqual(spyInit.callCount, 0)
    }

    func testNineTileGalleryGridMilestonesAndZeroBlankStateAtNineAndAbove() {
        let milestones: [(total: Int, expectedVisibleSpots: Int, expectedOverlay: String?)] = [
            (1, 1, nil),
            (3, 3, nil),
            (4, 4, nil),
            (8, 8, nil),
            (9, 9, nil),
            (10, 9, "+1"),
            (21, 9, "+12"),
            (50, 9, "+41")
        ]

        let galleryView = TestNineTileMessageGalleryView()
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 320))
        host.addSubview(galleryView)

        for milestone in milestones {
            let visibleCount = min(milestone.total, galleryView.maxVisibleItems)
            galleryView.totalItemsCount = milestone.total
            galleryView.content = (0..<visibleCount).map { _ in UIView() }

            let visibleSpots = galleryView.customItemSpots.filter { !$0.isHidden }
            XCTAssertEqual(
                visibleSpots.count,
                milestone.expectedVisibleSpots,
                "Total \(milestone.total) must render \(milestone.expectedVisibleSpots) non-hidden spots"
            )
            XCTAssertTrue(
                visibleSpots.allSatisfy { $0.subviews.count == 1 },
                "Every visible spot for total \(milestone.total) must contain an embedded preview view"
            )
            XCTAssertFalse(galleryView.isHidden)
            XCTAssertFalse(galleryView.previewsContainerView.isHidden)
            XCTAssertEqual(galleryView.moreItemsOverlay.text, milestone.expectedOverlay)
            XCTAssertEqual(galleryView.moreItemsOverlay.isHidden, milestone.expectedOverlay == nil)
        }
    }

    func testGalleryInjectorCapsTimelineAt9ViewsWhileGalleryOpensAll50ItemsInOrder() throws {
        let originalGalleryView = Components.default.galleryView
        Components.default.galleryView = TestNineTileMessageGalleryView.self
        defer { Components.default.galleryView = originalGalleryView }

        let message = try makeMediaMessage(imageCount: 50, fileCount: 0)
        let contentView = MessageContentView()
        contentView.content = message
        let injector = GalleryAttachmentViewInjector(contentView)
        injector.contentViewDidLayout(options: [.bubble])
        injector.contentViewContentDidChanged()

        XCTAssertEqual(injector.galleryView.maxVisibleItems, 9)
        XCTAssertEqual(
            injector.galleryView.content.count,
            9,
            "Timeline must instantiate at most 9 preview views for a 50-image message"
        )
        XCTAssertEqual(injector.galleryView.totalItemsCount, 50)
        XCTAssertEqual(injector.galleryView.moreItemsOverlay.text, "+41")
        XCTAssertFalse(injector.galleryView.moreItemsOverlay.isHidden)

        // GalleryViewController must resolve ALL 50 items from the message in exact order 0..49.
        let galleryVC = GalleryViewController()
        galleryVC.content = .init(message: message, currentPage: 8)
        XCTAssertEqual(galleryVC.items.count, 50)
        XCTAssertEqual(galleryVC.items.first?.id.index, 0)
        XCTAssertEqual(galleryVC.items[9].id.index, 9)
        XCTAssertEqual(galleryVC.items.last?.id.index, 49)

        // Reuse must reset totalItemsCount and overlay state cleanly.
        injector.contentViewDidPrepareForReuse()
        XCTAssertNil(injector.galleryView.totalItemsCount)
        XCTAssertTrue(injector.galleryView.content.isEmpty)
        XCTAssertTrue(injector.galleryView.isHidden)
    }

    func testMixedMediaAndDocumentAttachmentsUseBothGalleryAndFileInjectors() throws {
        let mixedMessage = try makeMediaMessage(imageCount: 12, fileCount: 2)
        let injectors = MixedAttachmentViewInjector.injectors(for: mixedMessage)
        XCTAssertEqual(injectors.count, 2)
        XCTAssertTrue(injectors.contains { $0 == GalleryAttachmentViewInjector.self })
        XCTAssertTrue(injectors.contains { $0 == FilesAttachmentViewInjector.self })
    }

    func testChannelAttachmentPayloadDecodesNullableLinkPreviewFields() throws {
        let json = """
        {
          "id": "link-row-1",
          "attachment_type": "linkPreview",
          "user_id": "user-1",
          "cid": "team:proj:chan-1",
          "url": "https://ermis.network/docs",
          "thumb_url": null,
          "file_name": null,
          "content_type": null,
          "content_length": null,
          "content_disposition": null,
          "message_id": null
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder.default.decode(ChannelAttachmentPayload.self, from: json)
        XCTAssertEqual(decoded.id, "link-row-1")
        XCTAssertEqual(decoded.attachmentType, .linkPreview)
        XCTAssertEqual(decoded.url, "https://ermis.network/docs")
        XCTAssertEqual(decoded.fileName, "")
        XCTAssertEqual(decoded.contentLength, 0)
        XCTAssertEqual(decoded.messageId, "")
    }

    func testChannelLinkAttachmentExtractorExtractsEnrichedAndPlainTextLinksWithoutDuplicates() throws {
        let cid = ChannelId(type: .team, projectId: "proj", id: "e2ee-links")
        let enrichedPayload = LinkAttachmentPayload(
            originalURL: try XCTUnwrap(URL(string: "https://ermis.network/")),
            title: "Ermis Network",
            titleLink: try XCTUnwrap(URL(string: "https://ermis.network")),
            previewURL: try XCTUnwrap(URL(string: "https://cdn.ermis.network/og.png"))
        )
        let linkAttachment = MessageAttachment<LinkAttachmentPayload>(
            id: AttachmentId(cid: cid, messageId: "msg-1", index: 0),
            type: .linkPreview,
            payload: enrichedPayload,
            thumbnailData: nil,
            uploadingState: nil
        )
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        let extracted = ChannelLinkAttachmentExtractor.extractFromMessage(
            messageId: "msg-1",
            cid: cid,
            userId: "user-1",
            user: nil,
            createdAt: now,
            updatedAt: now,
            text: "Visit https://ermis.network/ and read https://docs.ermis.network/guide. Also email test@ermis.network",
            linkAttachments: [linkAttachment]
        )

        XCTAssertEqual(extracted.count, 2, "Duplicate enriched URL must not repeat; mailto must be ignored")
        XCTAssertEqual(extracted[0].attachmentType, .linkPreview)
        XCTAssertEqual(extracted[0].url, "https://ermis.network")
        XCTAssertEqual(extracted[0].fileName, "Ermis Network")
        XCTAssertEqual(extracted[0].thumbUrl, "https://cdn.ermis.network/og.png")
        XCTAssertEqual(extracted[1].url, "https://docs.ermis.network/guide")
        XCTAssertEqual(extracted[1].fileName, "docs.ermis.network")
        XCTAssertNil(extracted[1].thumbUrl)
    }

    func testChannelLinkAttachmentExtractorMergesServerAndLocalLinksNewestFirst() {
        let cid = ChannelId(type: .team, projectId: "proj", id: "hybrid-links")
        let olderDate = Date(timeIntervalSince1970: 1_765_000_100)
        let newerDate = Date(timeIntervalSince1970: 1_765_000_200)

        let serverOlder = ChannelAttachmentPayload(
            id: "srv-1",
            attachmentType: .linkPreview,
            userId: "u1",
            cid: cid,
            url: "https://example.com/",
            thumbUrl: "https://example.com/thumb.png",
            fileName: "Example OG Title",
            messageId: "msg-old",
            createAt: olderDate
        )
        let localOlderDuplicate = ChannelAttachmentPayload(
            id: "msg-old:link:0",
            attachmentType: .linkPreview,
            userId: "u1",
            cid: cid,
            url: "https://example.com",
            thumbUrl: nil,
            fileName: "example.com",
            messageId: "msg-old",
            createAt: olderDate
        )
        let localNewerE2ee = ChannelAttachmentPayload(
            id: "msg-new:link:0",
            attachmentType: .linkPreview,
            userId: "u2",
            cid: cid,
            url: "https://ermis.network/e2ee",
            thumbUrl: nil,
            fileName: "ermis.network",
            messageId: "msg-new",
            createAt: newerDate
        )

        let merged = ChannelLinkAttachmentExtractor.mergeAndSort(
            serverItems: [serverOlder],
            localItems: [localOlderDuplicate, localNewerE2ee]
        )

        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].messageId, "msg-new")
        XCTAssertEqual(merged[0].url, "https://ermis.network/e2ee")
        XCTAssertEqual(merged[1].messageId, "msg-old")
        XCTAssertEqual(merged[1].fileName, "Example OG Title", "Richer server OG metadata must win dedupe")
        XCTAssertEqual(merged[1].thumbUrl, "https://example.com/thumb.png")
    }

    func testOriginalDownloadLoadManifestSucceedsForOrphanedDurableMessageDecryptDTO() async throws {
        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let storeLoaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !database.persistentStoreCoordinator.persistentStores.isEmpty },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [storeLoaded], timeout: 5), .completed)
        defer {
            for context in database.allContext { context.performAndWait { context.reset() } }
            for store in database.persistentStoreCoordinator.persistentStores {
                try? database.persistentStoreCoordinator.remove(store)
            }
        }

        let messageId = "orphaned-voice-\(UUID().uuidString)"
        let attachmentId = "77777777-7777-4777-8777-777777777777"
        let assetId = "88888888-8888-4888-8888-888888888888"
        let key = Data(repeating: 1, count: E2eeAttachmentFrameCryptoV1.keySize).base64EncodedString()
        let nonce = Data(repeating: 2, count: E2eeAttachmentFrameCryptoV1.noncePrefixSize).base64EncodedString()
        let manifest = E2eeAttachmentManifestV1(
            attachmentId: attachmentId,
            assets: [
                E2eeAttachmentManifestAssetV1(
                    assetId: assetId,
                    kind: .original,
                    cipherSize: 16_068,
                    cipherSha256: String(repeating: "a", count: 64),
                    frameSize: UInt32(E2eeAttachmentFrameCryptoV1.defaultFrameSize),
                    contentKey: key,
                    noncePrefix: nonce,
                    plaintextSize: 16_044,
                    plaintextSha256: String(repeating: "b", count: 64),
                    display: [
                        "attachment_type": .string("voiceRecording"),
                        "name": .string("CH1-R2I-0998-AUDIO-SIM.wav"),
                        "mime_type": .string("audio/wav"),
                        "duration": .number(1),
                    ]
                )
            ]
        )
        let payload = E2ePayload(
            text: "",
            attachments: [],
            e2eeAttachments: [manifest],
            stickerUrl: nil,
            authenticatedMetadata: E2eeAuthenticatedMessageMetadata(
                forwardCid: nil,
                forwardMessageId: nil,
                forwardParentCid: nil,
                attachmentIds: [attachmentId]
            )
        )
        try database.writeAndWait { session in
            try session.saveMessageDecrypt(
                payload: payload,
                messageId: messageId,
                ciphertextHash: Data([9])
            )
        }

        let resolved = try await E2eeAttachmentOriginalDownloadCoordinator.loadManifest(
            messageId: messageId,
            attachmentIndex: 0,
            reference: .init(attachmentId: attachmentId, assetId: assetId),
            database: database
        )
        XCTAssertEqual(resolved.attachmentId, attachmentId)
        XCTAssertEqual(resolved.assets.first(where: { $0.kind == .original })?.assetId, assetId)
    }

    func testOriginalDownloadLoadManifestRejectsDeletedMessage() async throws {
        let database = DatabaseContainer(kind: .inMemory, shouldResetEphemeralValuesOnStart: false)
        let storeLoaded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !database.persistentStoreCoordinator.persistentStores.isEmpty },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [storeLoaded], timeout: 5), .completed)
        defer {
            for context in database.allContext { context.performAndWait { context.reset() } }
            for store in database.persistentStoreCoordinator.persistentStores {
                try? database.persistentStoreCoordinator.remove(store)
            }
        }

        let messageId = "deleted-voice-\(UUID().uuidString)"
        let attachmentId = "77777777-7777-4777-8777-777777777778"
        let assetId = "88888888-8888-4888-8888-888888888889"
        let key = Data(repeating: 1, count: E2eeAttachmentFrameCryptoV1.keySize).base64EncodedString()
        let nonce = Data(repeating: 2, count: E2eeAttachmentFrameCryptoV1.noncePrefixSize).base64EncodedString()
        let manifest = E2eeAttachmentManifestV1(
            attachmentId: attachmentId,
            assets: [
                E2eeAttachmentManifestAssetV1(
                    assetId: assetId,
                    kind: .original,
                    cipherSize: 16_068,
                    cipherSha256: String(repeating: "a", count: 64),
                    frameSize: UInt32(E2eeAttachmentFrameCryptoV1.defaultFrameSize),
                    contentKey: key,
                    noncePrefix: nonce,
                    plaintextSize: 16_044,
                    plaintextSha256: String(repeating: "b", count: 64),
                    display: [
                        "attachment_type": .string("voiceRecording"),
                        "name": .string("deleted-voice.wav"),
                        "mime_type": .string("audio/wav"),
                        "duration": .number(1),
                    ]
                )
            ]
        )
        let payload = E2ePayload(
            text: "",
            attachments: [],
            e2eeAttachments: [manifest],
            stickerUrl: nil,
            authenticatedMetadata: E2eeAuthenticatedMessageMetadata(
                forwardCid: nil,
                forwardMessageId: nil,
                forwardParentCid: nil,
                attachmentIds: [attachmentId]
            )
        )
        try database.writeAndWait { session in
            let context = try XCTUnwrap(session as? NSManagedObjectContext)
            try session.saveMessageDecrypt(
                payload: payload,
                messageId: messageId,
                ciphertextHash: Data([10])
            )
            let author = UserDTO.loadOrCreate(id: "u1", projectId: "proj", context: context, cache: nil)
            let msg = MessageDTO.loadOrCreate(id: messageId, context: context, cache: nil)
            msg.cid = "team:proj:voice-del"
            msg.type = "deleted"
            msg.deletedAt = Date().bridgeDate
            msg.createdAt = Date().bridgeDate
            msg.updatedAt = Date().bridgeDate
            msg.text = ""
            msg.reactionScores = [:]
            msg.reactionCounts = [:]
            msg.mentionedUserIds = []
            msg.isSilent = false
            msg.mentionedAll = false
            msg.user = author
        }

        do {
            _ = try await E2eeAttachmentOriginalDownloadCoordinator.loadManifest(
                messageId: messageId,
                attachmentIndex: 0,
                reference: .init(attachmentId: attachmentId, assetId: assetId),
                database: database
            )
            XCTFail("Expected deleted message manifest load to fail closed")
        } catch let error as E2eeAttachmentOriginalDownloadError {
            guard case .missingMessage = error else {
                XCTFail("Expected .missingMessage, got \(error)")
                return
            }
        }
    }

    private func makeMediaMessage(imageCount: Int, fileCount: Int) throws -> ChatMessage {
        let cid = ChannelId(type: .team, projectId: "project", id: "media-50-test")
        let messageId = "msg-50-test"
        var attachments: [AnyMessageAttachment] = []
        for idx in 0..<imageCount {
            let url = try XCTUnwrap(URL(string: "https://cdn.example.test/photo_\(idx).jpg"))
            let payload = ImageAttachmentPayload(
                title: "photo_\(idx).jpg",
                imageRemoteURL: url,
                file: AttachmentFile(type: .jpeg, size: 1024, mimeType: "image/jpeg"),
                thumbnailData: nil,
                originalWidth: 800,
                originalHeight: 600
            )
            let att = MessageAttachment<ImageAttachmentPayload>(
                id: AttachmentId(cid: cid, messageId: messageId, index: idx),
                type: .image,
                payload: payload,
                thumbnailData: nil,
                uploadingState: nil
            )
            attachments.append(att.asAnyAttachment)
        }
        for offset in 0..<fileCount {
            let idx = imageCount + offset
            let url = try XCTUnwrap(URL(string: "https://cdn.example.test/doc_\(offset).pdf"))
            let payload = FileAttachmentPayload(
                title: "doc_\(offset).pdf",
                assetRemoteURL: url,
                file: AttachmentFile(type: .pdf, size: 2048, mimeType: "application/pdf")
            )
            let att = MessageAttachment<FileAttachmentPayload>(
                id: AttachmentId(cid: cid, messageId: messageId, index: idx),
                type: .file,
                payload: payload,
                thumbnailData: nil,
                uploadingState: nil
            )
            attachments.append(att.asAnyAttachment)
        }
        let author = ChatUser(
            id: "alice",
            projectId: "project",
            name: "Alice",
            imageURL: nil,
            phone: nil,
            email: nil,
            isOnline: true,
            isBanned: false,
            isFlaggedByCurrentUser: false,
            userRole: .user,
            createdAt: nil,
            updatedAt: nil,
            deactivatedAt: nil,
            lastActiveAt: nil,
            teams: [],
            language: nil
        )
        let now = Date()
        return ChatMessage(
            id: messageId,
            cid: cid,
            text: "caption-50",
            encryptedData: nil,
            mlsEpoch: nil,
            oldTexts: nil,
            type: .regular,
            command: nil,
            createdAt: now,
            locallyCreatedAt: nil,
            updatedAt: now,
            deletedAt: nil,
            arguments: nil,
            parentMessageId: nil,
            replyCount: 0,
            quotedMessageId: nil,
            quotedMessage: { nil },
            forwardChannelId: nil,
            isBounced: false,
            isSilent: false,
            isShadowed: false,
            reactionScores: [:],
            reactionCounts: [:],
            author: { author },
            mentionedUsers: { [] },
            mentionedAll: false,
            threadParticipants: { [] },
            threadParticipantsCount: { 0 },
            attachments: { attachments },
            latestReplies: { [] },
            localState: nil,
            isFlaggedByCurrentUser: false,
            latestReactions: { [] },
            currentUserReactions: { [] },
            currentUserReactionsCount: { 0 },
            isSentByCurrentUser: true,
            translations: nil,
            originalLanguage: nil,
            moderationDetails: nil,
            decryptedMessage: nil,
            readBy: { [] },
            readByCount: { 0 },
            underlyingContext: nil,
            textUpdatedAt: nil
        )
    }
}

private final class CountingE2eeInitializer: E2eeAttachmentInitializing {
    private(set) var callCount = 0

    func initializeE2eeAttachment(
        cid: ChannelId,
        request: InitE2eeAttachmentRequest
    ) async throws -> InitE2eeAttachmentResponse {
        callCount += 1
        throw E2eeAttachmentPreparationError.invalidInitResponse
    }
}

/// Mirrors `ErmisMessageGalleryView` 9-tile layout contract inside SDK tests.
private final class TestNineTileMessageGalleryView: MessageGalleryView {
    let customItemSpots: [UIView] = (0..<9).map { _ in UIView().withoutAutoresizingMaskConstraints }
    let extraPreviewsContainerView = ContainerStackView().withoutAutoresizingMaskConstraints

    override var maxVisibleItems: Int {
        customItemSpots.count
    }

    override func setUpUI() {
        previewsContainerView.axis = .vertical
        previewsContainerView.distribution = .equal
        previewsContainerView.alignment = .fill
        previewsContainerView.spacing = 4
        embed(previewsContainerView)

        for (stack, range) in [
            (topPreviewContainerView, 0..<3),
            (bottomPreviewContainerView, 3..<6),
            (extraPreviewsContainerView, 6..<9)
        ] {
            stack.axis = .horizontal
            stack.distribution = .equal
            stack.alignment = .fill
            stack.spacing = 4
            previewsContainerView.addArrangedSubview(stack)
            for idx in range {
                stack.addArrangedSubview(customItemSpots[idx])
            }
        }
        addSubview(moreItemsOverlay)
        moreItemsOverlay.pin(to: customItemSpots[8])
    }

    override func contentDidChanged() {
        customItemSpots.flatMap(\.subviews).forEach { $0.removeFromSuperview() }
        guard !content.isEmpty else {
            isHidden = true
            return
        }
        isHidden = false
        if content.count == 1 {
            zip(customItemSpots, content).forEach { $0.embed($1) }
        } else if content.count == 3 {
            customItemSpots[0].embed(content[0])
            customItemSpots[1].embed(content[1])
            customItemSpots[3].embed(content[2])
        } else if content.count == 4 {
            customItemSpots[0].embed(content[0])
            customItemSpots[1].embed(content[1])
            customItemSpots[3].embed(content[2])
            customItemSpots[4].embed(content[3])
        } else {
            zip(customItemSpots, content).forEach { $0.embed($1) }
        }
        customItemSpots.forEach { $0.isHidden = $0.subviews.isEmpty }
        topPreviewContainerView.isHidden = topPreviewContainerView.subviews.allSatisfy(\.isHidden)
        bottomPreviewContainerView.isHidden = bottomPreviewContainerView.subviews.allSatisfy(\.isHidden)
        extraPreviewsContainerView.isHidden = extraPreviewsContainerView.subviews.allSatisfy(\.isHidden)
        previewsContainerView.isHidden = previewsContainerView.subviews.allSatisfy(\.isHidden)
        let effectiveTotalCount = max(totalItemsCount ?? content.count, content.count)
        let notShownPreviewsCount = effectiveTotalCount - maxVisibleItems
        moreItemsOverlay.text = notShownPreviewsCount > 0 ? "+\(notShownPreviewsCount)" : nil
        moreItemsOverlay.isHidden = moreItemsOverlay.text == nil
        bringSubviewToFront(moreItemsOverlay)
    }
}
