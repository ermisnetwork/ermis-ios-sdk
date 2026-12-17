//
// Copyright 2025 Ermis Inc.
//

import CoreData
import Foundation
import UIKit
import AVFoundation
import Photos

enum StandardVideoUploadProgress {
    private static let originalWeight = 0.9

    static func original(_ progress: Double) -> Double {
        min(originalWeight, max(0, progress) * originalWeight)
    }

    static func thumbnail(_ progress: Double) -> Double {
        min(1, originalWeight + max(0, progress) * (1 - originalWeight))
    }
}

enum PreparedAttachmentSourcePersistence {
    /// Persists the prepared file URL on Core Data's single writable context and returns only an
    /// immutable model snapshot. This is safe to call from PhotoKit and file-I/O callbacks.
    static func persist(
        database: DatabaseContainer,
        id: AttachmentId,
        localURL: URL
    ) throws -> AnyMessageAttachment {
        var model: AnyMessageAttachment?
        try database.writeAndWait { session in
            guard let attachment = session.attachment(id: id) else {
                throw ClientError.AttachmentDoesNotExist(id: id)
            }
            attachment.localURL = localURL
            model = attachment.asAnyModel()
        }
        guard let model else {
            throw ClientError.AttachmentDoesNotExist(id: id)
        }
        return model
    }
}

/// Observers the storage for attachments in a `.pendingUpload` state and uploads data from `localURL` to backend.
///
/// Uploading of the attachment has the following phases:
///     1. When an attachment with `pendingUpload` state local state appears in the db,
///     the uploaded enqueues it in the uploading queue.
///     2. When the attachment is being uploaded, its local state reflects the progress `.uploading(progress: [0, 1])`.
///     The message state is also updated so FRC receive message updates when attachments are changed.
///     3. If the operation is successful the local state of the attachment is changed to `.uploaded`.
///     If the operation fails the local state is set to `.uploadedFailed`.
///
// TODO:
/// - Upload attachments in order declared by `locallyCreatedAt`
/// - Start uploading attachments when connection status changes (offline -> online)
///
class AttachmentQueueUploader: Worker {
    @Atomic private var pendingAttachmentIDs: Set<AttachmentId> = []
    @Atomic private var pendingE2eeMessageIDs: Set<MessageId> = []
    @Atomic private var observedE2eeTransferStates: [String: E2eeTransferProgress] = [:]

    private let observer: ListDatabaseObserver<AttachmentDTO, AttachmentDTO>
    private let attachmentPostProcessor: UploadedAttachmentPostProcessor?
    private let attachmentUpdater = AnyAttachmentUpdater()
    private let attachmentStorage: AttachmentStorage
    private let e2eePreparationCoordinator: E2eeAttachmentPreparationCoordinator?
    private let currentUserId: () -> UserId?
    private var e2eeTransferObserverId: UUID?

    var minSignificantUploadingProgressChange: Double = 0.05

    init(
        database: DatabaseContainer,
        apiClient: APIClient,
        attachmentPostProcessor: UploadedAttachmentPostProcessor?,
        attachmentStorageBaseURL: URL? = nil,
        e2eePreparationCoordinator: E2eeAttachmentPreparationCoordinator? = nil,
        currentUserId: @escaping () -> UserId? = { nil }
    ) {
        observer = .init(
            context: database.backgroundReadOnlyContext,
            fetchRequest: AttachmentDTO.pendingUploadFetchRequest(),
            itemCreator: { $0 }
        )
        
        self.attachmentPostProcessor = attachmentPostProcessor
        self.attachmentStorage = AttachmentStorage(baseURL: attachmentStorageBaseURL)
        self.e2eePreparationCoordinator = e2eePreparationCoordinator
        self.currentUserId = currentUserId

        super.init(database: database, apiClient: apiClient)

        startObservingE2eeTransfers()
        startObserving()
    }

    /// Re-fetches pending attachments persisted from another process (e.g. Share Extension)
    /// into the shared App Group Core Data store while the main app was already alive.
    func refreshCrossProcessPendingUploads() {
        database.backgroundReadOnlyContext.perform { [weak self] in
            guard let self else { return }
            self.database.backgroundReadOnlyContext.refreshAllObjects()
            do {
                try self.observer.startObserving()
                let changes = self.observer.items.map {
                    ListChange.insert($0, index: .init(item: 0, section: 0))
                }
                if !changes.isEmpty {
                    self.handleChanges(changes: changes)
                }
            } catch {
                log.error("[ATTACHMENT_UPLOAD] state=cross_process_refresh_failed \(PrivacySafeLogMetadata.errorFields(error))")
            }
        }
    }

    deinit {
        if let e2eeTransferObserverId {
            e2eePreparationCoordinator?.removeTransferObserver(e2eeTransferObserverId)
        }
    }

    // MARK: - Private

    private func startObserving() {
        do {
            try observer.startObserving()
            observer.onChange = { [weak self] in self?.handleChanges(changes: $0) }
            let changes = observer.items.map { ListChange.insert($0, index: .init(item: 0, section: 0)) }
            handleChanges(changes: changes)
        } catch {
            log.error("[ATTACHMENT_UPLOAD] state=observer_start_failed \(PrivacySafeLogMetadata.errorFields(error))")
        }
    }

    private func startObservingE2eeTransfers() {
        e2eeTransferObserverId = e2eePreparationCoordinator?.addTransferObserver { [weak self] attempt in
            self?.applyE2eeTransferSnapshot(attempt)
        }
    }

    private func applyE2eeTransferSnapshot(_ attempt: PendingE2eeTransferAttempt) {
        guard attempt.accountId == currentUserId() else { return }
        let progress = attempt.publicProgress
        var shouldApply = false
        _observedE2eeTransferStates.mutate { [minSignificantUploadingProgressChange] states in
            let previous = states[attempt.attemptId]
            let phaseChanged = previous?.phase != progress.phase
                || previous?.failureReason != progress.failureReason
            let progressChangedEnough = previous == nil
                || progress.fractionCompleted >= 1
                || progress.fractionCompleted - (previous?.fractionCompleted ?? 0)
                    >= minSignificantUploadingProgressChange
            guard phaseChanged || progressChangedEnough else { return }
            states[attempt.attemptId] = progress
            shouldApply = true
        }
        guard shouldApply else { return }

        let isTerminal = attempt.phase == .failedRetryable
            || attempt.phase == .failedTerminal
            || attempt.phase == .canceled
            || attempt.phase == .confirmed
        if isTerminal {
            _pendingE2eeMessageIDs.mutate { $0.remove(attempt.messageId) }
        } else {
            _pendingE2eeMessageIDs.mutate { $0.insert(attempt.messageId) }
        }

        let visibleProgress = progress.presentationFractionCompleted
        let percent = Int((visibleProgress * 100).rounded(.down))
        log.info("[E2EE_ATTACHMENT] stage=state phase=\(attempt.phase.rawValue) visible_progress=\(percent)")
        database.write { [minSignificantUploadingProgressChange] session in
            guard let message = session.message(id: attempt.messageId) else { return }
            switch attempt.phase {
            case .failedRetryable, .failedTerminal, .canceled:
                message.localMessageState = .sendingFailed
                message.attachments.forEach { $0.localState = .uploadingFailed }
            case .confirmed:
                message.attachments.forEach { $0.localState = .uploaded }
            default:
                // A durable retry revives the transfer after the previous cancellation/failure
                // projection marked the message as failed. Keep the message sendable while the
                // attachment remains below 100%; the MessageSender predicate still waits for all
                // attachment rows to become uploaded, while the E2EE finalizer sends directly
                // after Bellboy completion.
                if message.localMessageState == .sendingFailed {
                    message.localMessageState = .pendingSend
                }
                for attachment in message.attachments {
                    let currentProgress: Double
                    if case let .uploading(value) = attachment.localState {
                        currentProgress = value
                    } else {
                        currentProgress = 0
                    }
                    let newProgress = max(currentProgress, visibleProgress)
                    let shouldPersist = newProgress >= 1
                        || newProgress - currentProgress >= minSignificantUploadingProgressChange
                        || attachment.localState != .uploading(progress: currentProgress)
                    if shouldPersist {
                        attachment.localState = .uploading(progress: newProgress)
                    }
                }
            }
        }
    }

    private func handleChanges(changes: [ListChange<AttachmentDTO>]) {
        guard !changes.isEmpty else { return }

        // Only start uploading attachment when inserted and it is present in pendingAttachmentIds
        database.backgroundReadOnlyContext.perform { [weak self] in
            self?._pendingAttachmentIDs.mutate { pendingAttachmentIDs in
                let newAttachmentIds = Set(changes.attachmentIDs).subtracting(pendingAttachmentIDs)
                newAttachmentIds.forEach {
                    pendingAttachmentIDs.insert($0)
                }
                newAttachmentIds.forEach { id in
                    self?.uploadAttachment(with: id)
                }
            }
        }
    }

    private func uploadAttachment(with id: AttachmentId) {
        database.backgroundReadOnlyContext.perform { [weak self] in
            guard let self,
                  let attachment = self.database.backgroundReadOnlyContext.attachment(id: id) else {
                self?.removePendingAttachment(with: id)
                return
            }
            // Never downgrade an attachment to the standard plaintext lane just because its
            // durable channel relationship is temporarily unavailable during reconciliation.
            guard let channel = attachment.message.channel else {
                log.error("[ATTACHMENT_ROUTE] lane=blocked reason=channel_unavailable")
                self.updateAttachmentIfNeeded(
                    attachmentId: id,
                    uploadedAttachment: nil,
                    newState: .uploadingFailed
                ) {
                    self.removePendingAttachment(with: id)
                }
                return
            }
            if channel.isE2eeEnabled {
                log.debug("[ATTACHMENT_ROUTE] lane=e2ee")
                if let accountId = self.currentUserId(),
                   let coordinator = self.e2eePreparationCoordinator,
                   coordinator.hasDurableAttempt(
                       messageId: id.messageId,
                       accountId: accountId
                   ) {
                    // MessageSender resets in-progress attachment rows to `pendingUpload` after a
                    // process death. A durable E2EE attempt is authoritative here: replay its
                    // phase and reconcile URLSession instead of reading an expired Photos picker
                    // URL or creating a duplicate Bellboy attachment attempt.
                    log.info(
                        "[E2EE_ATTACHMENT] stage=durable_retry state=attempt_found"
                    )
                    self.removePendingAttachment(with: id)
                    coordinator.retryAndResumeDurableTransfer(
                        messageId: id.messageId,
                        accountId: accountId
                    )
                    return
                }
                self.prepareE2eeAttachmentSource(with: id)
            } else {
                log.debug("[ATTACHMENT_ROUTE] lane=standard")
                self.uploadStandardAttachment(with: id)
            }
        }
    }

    private func uploadStandardAttachment(with id: AttachmentId) {
        prepareAttachmentForUpload(with: id) { [weak self] attachment, error in
            guard error == nil else {
                let fields = error.map(PrivacySafeLogMetadata.errorFields) ?? "error_type=unknown error_domain=other error_code=0"
                log.error("[ATTACHMENT_UPLOAD] state=source_prepare_failed \(fields)")
                self?.updateAttachmentIfNeeded(attachmentId: id, uploadedAttachment: nil, newState: .uploadingFailed)
                return
            }
            guard let attachment = attachment else {
                self?.removePendingAttachment(with: id)
                return
            }

            self?.apiClient.uploadAttachment(
                attachment,
                progress: {
                    let visibleProgress = attachment.type == .video
                        ? StandardVideoUploadProgress.original($0)
                        : $0
                    self?.updateAttachmentIfNeeded(
                        attachmentId: id,
                        uploadedAttachment: nil,
                        newState: .uploading(progress: visibleProgress),
                        completion: {}
                    )
                },
                completion: { result in
                    if attachment.type == .video {
                        guard var uploadedAttachment = result.value else {
                            self?.finishStandardUpload(
                                attachmentId: id,
                                uploadedAttachment: nil,
                                state: .uploadingFailed
                            )
                            return
                        }
                        self?.uploadVideoThumbnail(
                            of: attachment,
                            progress: { thumbnailProgress in
                                self?.updateAttachmentIfNeeded(
                                    attachmentId: id,
                                    uploadedAttachment: nil,
                                    newState: .uploading(
                                        progress: StandardVideoUploadProgress.thumbnail(
                                            thumbnailProgress
                                        )
                                    ),
                                    completion: {}
                                )
                            },
                            completion: { [weak self] thumbnailResult in
                                guard let uploadedThumbnail = thumbnailResult.value else {
                                    self?.finishStandardUpload(
                                        attachmentId: id,
                                        uploadedAttachment: nil,
                                        state: .uploadingFailed
                                    )
                                    return
                                }
                                uploadedAttachment = UploadedAttachment(
                                    attachment: uploadedAttachment.attachment,
                                    remoteURL: uploadedAttachment.remoteURL,
                                    thumbnailURL: uploadedThumbnail.remoteURL
                                )
                                self?.finishStandardUpload(
                                    attachmentId: id,
                                    uploadedAttachment: uploadedAttachment,
                                    state: .uploaded
                                )
                            }
                        )
                    } else {
                        self?.finishStandardUpload(
                            attachmentId: id,
                            uploadedAttachment: result.value,
                            state: result.error == nil ? .uploaded : .uploadingFailed
                        )
                    }
                }
            )
        }
    }

    private func finishStandardUpload(
        attachmentId: AttachmentId,
        uploadedAttachment: UploadedAttachment?,
        state: LocalAttachmentState
    ) {
        updateAttachmentIfNeeded(
            attachmentId: attachmentId,
            uploadedAttachment: uploadedAttachment,
            newState: state,
            completion: { [weak self] in
                self?.removePendingAttachment(with: attachmentId)
            }
        )
    }

    /// E2EE must fail closed: this path materializes the Photos/item-provider URL but never calls
    /// the legacy plaintext upload endpoint.
    private func prepareE2eeAttachmentSource(with id: AttachmentId) {
        guard e2eePreparationCoordinator != nil else {
            log.error("[E2EE_ATTACHMENT] stage=route_failed reason=coordinator_unavailable")
            updateAttachmentIfNeeded(
                attachmentId: id,
                uploadedAttachment: nil,
                newState: .uploadingFailed
            )
            removePendingAttachment(with: id)
            return
        }

        database.backgroundReadOnlyContext.perform { [weak self] in
            guard let self,
                  let dto = self.database.backgroundReadOnlyContext.attachment(id: id),
                  let sourceURL = dto.localURL else {
                self?.failE2eeAttachment(id, stage: "source_lookup", error: ClientError.AttachmentDoesNotExist(id: id))
                return
            }
            let assetId = dto.assetId
            let attachmentType = dto.attachmentType
            let destination = self.attachmentStorage.sandboxedURL(for: id, temporaryURL: sourceURL)
            if self.attachmentStorage.fileExists(at: destination) {
                self.persistPreparedE2eeSource(id: id, localURL: destination)
                return
            }

            if sourceURL.isTemporaryItemProviderURL, let assetId {
                let result = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
                guard let asset = result.firstObject,
                      let resource = Self.preferredResource(for: asset) else {
                    self.failE2eeAttachment(
                        id,
                        stage: "photos_resolve",
                        error: ClientError.AttachmentDoesNotExist(id: id)
                    )
                    return
                }
                if attachmentType == .image {
                    self.materializeE2eePhotoAsset(
                        asset,
                        id: id,
                        destination: destination
                    )
                    return
                }
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                let partialURL = self.attachmentStorage.partialURL(for: destination)
                try? FileManager.default.removeItem(at: partialURL)
                PHAssetResourceManager.default().writeData(
                    for: resource,
                    toFile: partialURL,
                    options: options
                ) { [weak self] error in
                    guard let self else { return }
                    if let error {
                        try? FileManager.default.removeItem(at: partialURL)
                        self.failE2eeAttachment(id, stage: "photos_copy", error: error)
                    } else {
                        do {
                            try self.attachmentStorage.promotePreparedSource(
                                partialURL,
                                to: destination
                            )
                            self.persistPreparedE2eeSource(id: id, localURL: destination)
                        } catch {
                            try? FileManager.default.removeItem(at: partialURL)
                            self.failE2eeAttachment(id, stage: "photos_promote", error: error)
                        }
                    }
                }
                return
            }

            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                do {
                    try self.attachmentStorage.storeAttachmentPreservingOriginal(
                        id: id,
                        temporaryURL: sourceURL
                    )
                    self.persistPreparedE2eeSource(id: id, localURL: destination)
                } catch {
                    self.failE2eeAttachment(id, stage: "source_copy", error: error)
                }
            }
        }
    }

    /// PhotoKit may expose the original HEIC/HEIF resource even when the composer metadata says
    /// `image/jpeg`. Encrypting those raw bytes under a JPEG manifest makes the preview readable
    /// but the original undecodable by Web and iOS viewers. The plaintext "original" for this
    /// message is therefore materialized as an actual JPEG before E2EE framing.
    private func materializeE2eePhotoAsset(
        _ asset: PHAsset,
        id: AttachmentId,
        destination: URL
    ) {
        let partialURL = attachmentStorage.partialURL(for: destination)
        try? FileManager.default.removeItem(at: partialURL)

        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .none
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: PHImageManagerMaximumSize,
            contentMode: .aspectFit,
            options: options
        ) { [weak self] image, _ in
            guard let self else { return }
            do {
                guard let jpegData = image?.jpegData(compressionQuality: 0.92) else {
                    throw ClientError.AttachmentDoesNotExist(id: id)
                }
                try jpegData.write(to: partialURL, options: .atomic)
                try self.attachmentStorage.promotePreparedSource(partialURL, to: destination)
                self.persistPreparedE2eeSource(id: id, localURL: destination)
            } catch {
                try? FileManager.default.removeItem(at: partialURL)
                self.failE2eeAttachment(id, stage: "photos_image_materialize", error: error)
            }
        }
    }

    private func persistPreparedE2eeSource(id: AttachmentId, localURL: URL) {
        database.write({ session in
            guard let attachment = session.attachment(id: id) else {
                throw ClientError.AttachmentDoesNotExist(id: id)
            }
            attachment.localURL = localURL
            attachment.localState = .uploading(progress: 0)
        }, completion: { [weak self] error in
            guard let self else { return }
            if let error {
                self.failE2eeAttachment(id, stage: "source_persist", error: error)
                return
            }
            self.removePendingAttachment(with: id)
            self.startE2eeMessageIfReady(messageId: id.messageId)
        })
    }

    private struct E2eePendingMessageSnapshot {
        let messageId: MessageId
        let cid: String
        let attachments: [AnyMessageAttachment]
    }

    private func startE2eeMessageIfReady(messageId: MessageId) {
        database.backgroundReadOnlyContext.perform { [weak self] in
            guard let self,
                  let message = self.database.backgroundReadOnlyContext.message(id: messageId),
                  let cid = message.cid,
                  message.channel?.isE2eeEnabled == true else { return }
            let ordered = message.attachments.sorted { lhs, rhs in
                let lhsIndex = lhs.attachmentID?.index ?? Int.max
                let rhsIndex = rhs.attachmentID?.index ?? Int.max
                if lhsIndex != rhsIndex {
                    return lhsIndex < rhsIndex
                }
                return (lhs.attachmentID?.rawValue ?? "") < (rhs.attachmentID?.rawValue ?? "")
            }
            let models = ordered.compactMap { $0.asAnyModel() }
            guard !ordered.isEmpty,
                  ordered.allSatisfy({ $0.localState == .uploading(progress: 0) }),
                  models.count == ordered.count else { return }
            var shouldStart = false
            self._pendingE2eeMessageIDs.mutate {
                shouldStart = $0.insert(messageId).inserted
            }
            guard shouldStart else { return }
            self.startE2eePreparation(
                E2eePendingMessageSnapshot(
                    messageId: messageId,
                    cid: cid,
                    attachments: models
                )
            )
        }
    }

    private func startE2eePreparation(_ snapshot: E2eePendingMessageSnapshot) {
        guard let accountId = currentUserId(),
              let coordinator = e2eePreparationCoordinator else {
            failE2eeMessage(
                messageId: snapshot.messageId,
                stage: "preflight",
                error: ClientError.CurrentUserDoesNotExist()
            )
            return
        }
        let inputs = snapshot.attachments.compactMap(Self.e2eePreparationInput)
        guard inputs.count == snapshot.attachments.count else {
            failE2eeMessage(
                messageId: snapshot.messageId,
                stage: "metadata",
                error: E2eeAttachmentPreparationError.sourceUnavailable
            )
            return
        }
        log.info("[E2EE_ATTACHMENT] stage=preparing count=\(inputs.count)")
        coordinator.prepareAndSchedule(
            accountId: accountId,
            messageId: snapshot.messageId,
            cid: snapshot.cid,
            attachments: inputs
        ) { [weak self] result in
            switch result {
            case .success:
                log.info("[E2EE_ATTACHMENT] stage=background_upload_scheduled count=\(inputs.count)")
            case .failure(let error):
                self?.failE2eeMessage(
                    messageId: snapshot.messageId,
                    stage: "prepare_or_schedule",
                    error: error
                )
            }
        }
    }

    private static func e2eePreparationInput(
        _ attachment: AnyMessageAttachment
    ) -> E2eeAttachmentPreparationInput? {
        guard let uploading = attachment.uploadingState else { return nil }
        let display = e2eeDisplayMetadata(for: attachment)
        return E2eeAttachmentPreparationInput(
            sourceURL: uploading.localFileURL,
            title: attachment.title,
            mimeType: attachment.mimetype,
            display: display,
            generatesImagePreview: attachment.type == .image,
            generatesVideoPreview: attachment.type == .video,
            videoDuration: attachment.attachment(payloadType: VideoAttachmentPayload.self)?.duration
        )
    }

    /// Builds the encrypted manifest display metadata for an outgoing attachment.
    /// Voice classification must be explicit: MIME alone describes an audio file, not whether the
    /// sender intended the compact voice-message playback experience.
    static func e2eeDisplayMetadata(
        for attachment: AnyMessageAttachment
    ) -> [String: RawJSON] {
        var display: [String: RawJSON] = [
            "size": .number(Double(attachment.uploadingState?.file.size ?? 0)),
            // Sender intent is authenticated inside the manifest. Receivers must not turn a file
            // attachment into an inline player merely because its original MIME starts with video/.
            "attachment_type": .string(attachment.type.rawValue)
        ]
        if let title = attachment.title { display["name"] = .string(title) }
        if let mimeType = attachment.mimetype { display["mime_type"] = .string(mimeType) }
        if let image = attachment.attachment(payloadType: ImageAttachmentPayload.self) {
            if let width = image.originalWidth { display["width"] = .number(width) }
            if let height = image.originalHeight { display["height"] = .number(height) }
        } else if let video = attachment.attachment(payloadType: VideoAttachmentPayload.self),
                  let duration = video.duration {
            display["duration"] = .number(duration)
        } else if let voice = attachment.attachment(payloadType: VoiceRecordingAttachmentPayload.self) {
            if let duration = voice.duration {
                display["duration"] = .number(duration)
            }
            if let waveform = voice.waveformData {
                display["waveform_data"] = .array(
                    waveform.map { .number(Double($0)) }
                )
            }
        }
        return display
    }

    /// A Live Photo or edited asset can expose several resources. E2EE must stage media bytes,
    /// never an adjustment sidecar or paired resource selected only by array position.
    private static func preferredResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferredTypes: [PHAssetResourceType]
        switch asset.mediaType {
        case .image:
            preferredTypes = [.photo, .fullSizePhoto, .alternatePhoto]
        case .video:
            preferredTypes = [.video, .fullSizeVideo]
        default:
            preferredTypes = []
        }
        for type in preferredTypes {
            if let resource = resources.first(where: { $0.type == type }) {
                return resource
            }
        }
        return resources.first(where: {
            $0.type != .adjustmentData && $0.type != .pairedVideo
        })
    }

    private func failE2eeAttachment(_ id: AttachmentId, stage: String, error: Error) {
        log.error("[E2EE_ATTACHMENT] stage=\(stage) result=failed error=\(type(of: error))")
        updateAttachmentIfNeeded(
            attachmentId: id,
            uploadedAttachment: nil,
            newState: .uploadingFailed
        ) {
            self.removePendingAttachment(with: id)
        }
    }

    private func failE2eeMessage(messageId: MessageId, stage: String, error: Error) {
        log.error("[E2EE_ATTACHMENT] stage=\(stage) result=failed error=\(type(of: error))")
        database.write({ session in
            guard let message = session.message(id: messageId) else { return }
            message.localMessageState = .sendingFailed
            message.attachments.forEach { $0.localState = .uploadingFailed }
        }, completion: { [weak self] _ in
            self?._pendingE2eeMessageIDs.mutate { $0.remove(messageId) }
        })
    }

    private func uploadVideoThumbnail(
        of videoAttachment: AnyMessageAttachment,
        progress: ((Double) -> Void)?,
        completion: @escaping (Result<UploadedAttachment, Error>) -> Void
    ) {
        let commonError = NSError(domain: "Upload video thumbnail failed", code: 999)
        guard let localVideoUrl = videoAttachment.uploadingState?.localFileURL else {
            completion(.failure(commonError))
            return
        }

        self.generateThumbnailForAsset(with: localVideoUrl) { [weak self] result in
            switch result {
            case .success(let thumbnailImage):
                guard let url = try? self?.temporaryLocalFileUrl(of: thumbnailImage),
                      let attachmentFile = try? AttachmentFile(url: url, fileSize: nil) else {
                    completion(.failure(commonError))
                    return
                }

                let thumbnailAttachment = AnyMessageAttachment(id: videoAttachment.id,
                                                               type: .image,
                                                               payload: .init(),
                                                               thumbnailData: nil,
                                                               uploadingState: .init(localFileURL: url,
                                                                                     state: .pendingUpload,
                                                                                     file: attachmentFile))
                guard let self else {
                    try? FileManager.default.removeItem(at: url)
                    completion(.failure(commonError))
                    return
                }
                self.apiClient.uploadVideoThumbnail(
                    attachment: thumbnailAttachment,
                    progress: progress
                ) { result in
                    try? FileManager.default.removeItem(at: url)
                    completion(result)
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func prepareAttachmentForUpload(with id: AttachmentId, completion: @escaping (AnyMessageAttachment?, Error?) -> Void) {
        database.backgroundReadOnlyContext.perform { [weak self] in
            guard let self,
                  let attachment = self.database.backgroundReadOnlyContext.attachment(id: id),
                  let sourceURL = attachment.localURL else {
                self?.finishStandardSourcePreparation(
                    completion: completion,
                    model: nil,
                    error: ClientError.AttachmentDoesNotExist(id: id)
                )
                return
            }

            // Snapshot only immutable values. A managed `AttachmentDTO` must never escape this
            // context into a PhotoKit callback or a file-I/O queue.
            let assetId = attachment.assetId
            let attachmentType = attachment.attachmentType
            let destination = self.attachmentStorage.sandboxedURL(
                for: id,
                temporaryURL: sourceURL
            )

            if self.attachmentStorage.fileExists(at: destination) {
                self.persistPreparedStandardSource(
                    id: id,
                    localURL: destination,
                    completion: completion
                )
                return
            }

            if sourceURL.isTemporaryItemProviderURL, let assetId {
                let fetchResult = PHAsset.fetchAssets(
                    withLocalIdentifiers: [assetId],
                    options: nil
                )
                guard let asset = fetchResult.firstObject,
                      let resource = Self.preferredResource(for: asset) else {
                    log.error("Asset does not exist", subsystems: .offlineSupport)
                    self.finishStandardSourcePreparation(
                        completion: completion,
                        model: nil,
                        error: ClientError.AttachmentDoesNotExist(id: id)
                    )
                    return
                }
                self.materializeStandardPhotoAsset(
                    asset,
                    resource: resource,
                    id: id,
                    destination: destination,
                    completion: completion
                )
                return
            }

            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                do {
                    let localURL: URL
                    if attachmentType == .image {
                        localURL = try self.attachmentStorage.storeAttachment(
                            id: id,
                            temporaryURL: sourceURL
                        )
                    } else {
                        localURL = try self.attachmentStorage.storeAttachmentPreservingOriginal(
                            id: id,
                            temporaryURL: sourceURL
                        )
                    }
                    self.persistPreparedStandardSource(
                        id: id,
                        localURL: localURL,
                        completion: completion
                    )
                } catch {
                    log.error(
                        "[ATTACHMENT_UPLOAD] state=source_copy_failed \(PrivacySafeLogMetadata.errorFields(error))",
                        subsystems: .offlineSupport
                    )
                    self.finishStandardSourcePreparation(
                        completion: completion,
                        model: nil,
                        error: ClientError.AttachmentDoesNotExist(id: id)
                    )
                }
            }
        }
    }

    private func materializeStandardPhotoAsset(
        _ asset: PHAsset,
        resource: PHAssetResource,
        id: AttachmentId,
        destination: URL,
        completion: @escaping (AnyMessageAttachment?, Error?) -> Void
    ) {
        let partialURL = attachmentStorage.partialURL(for: destination)
        try? FileManager.default.removeItem(at: partialURL)

        if asset.mediaType == .image {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: PHImageManagerMaximumSize,
                contentMode: .aspectFit,
                options: options
            ) { [weak self] image, _ in
                guard let self else { return }
                do {
                    guard let imageData = image?.jpegData(compressionQuality: 0.5) else {
                        throw ClientError.AttachmentDoesNotExist(id: id)
                    }
                    try imageData.write(to: partialURL, options: .atomic)
                    try self.attachmentStorage.promotePreparedSource(
                        partialURL,
                        to: destination
                    )
                    self.persistPreparedStandardSource(
                        id: id,
                        localURL: destination,
                        completion: completion
                    )
                } catch {
                    try? FileManager.default.removeItem(at: partialURL)
                    self.finishStandardSourcePreparation(
                        completion: completion,
                        model: nil,
                        error: error
                    )
                }
            }
            return
        }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        PHAssetResourceManager.default().writeData(
            for: resource,
            toFile: partialURL,
            options: options
        ) { [weak self] error in
            guard let self else { return }
            do {
                if let error { throw error }
                try self.attachmentStorage.promotePreparedSource(
                    partialURL,
                    to: destination
                )
                self.persistPreparedStandardSource(
                    id: id,
                    localURL: destination,
                    completion: completion
                )
            } catch {
                try? FileManager.default.removeItem(at: partialURL)
                log.error(
                    "[ATTACHMENT_UPLOAD] state=photo_copy_failed \(PrivacySafeLogMetadata.errorFields(error))",
                    subsystems: .offlineSupport
                )
                self.finishStandardSourcePreparation(
                    completion: completion,
                    model: nil,
                    error: error
                )
            }
        }
    }

    private func persistPreparedStandardSource(
        id: AttachmentId,
        localURL: URL,
        completion: @escaping (AnyMessageAttachment?, Error?) -> Void
    ) {
        do {
            let model = try PreparedAttachmentSourcePersistence.persist(
                database: database,
                id: id,
                localURL: localURL
            )
            finishStandardSourcePreparation(
                completion: completion,
                model: model,
                error: nil
            )
        } catch {
            finishStandardSourcePreparation(
                completion: completion,
                model: nil,
                error: error
            )
        }
    }

    private func finishStandardSourcePreparation(
        completion: @escaping (AnyMessageAttachment?, Error?) -> Void,
        model: AnyMessageAttachment?,
        error: Error?
    ) {
        DispatchQueue.main.async {
            completion(model, error)
        }
    }

    private func removePendingAttachment(with id: AttachmentId) {
        _pendingAttachmentIDs.mutate { $0.remove(id) }
    }

    private func updateAttachmentIfNeeded(
        attachmentId: AttachmentId,
        uploadedAttachment: UploadedAttachment?,
        newState: LocalAttachmentState,
        completion: @escaping () -> Void = {}
    ) {
        database.write({ [minSignificantUploadingProgressChange, weak self] session in
            guard let attachmentDTO = session.attachment(id: attachmentId) else { return }

            var stateHasChanged: Bool {
                guard
                    case let .uploading(lastProgress) = attachmentDTO.localState,
                    case let .uploading(currentProgress) = newState
                else {
                    return attachmentDTO.localState != newState
                }

                return (currentProgress - lastProgress) >= minSignificantUploadingProgressChange
            }

            guard stateHasChanged else { return }

            // Update attachment local state.
            attachmentDTO.localState = newState

            let message = attachmentDTO.message

            // When all attachments finish uploading, mark message pending send
            if newState == .uploaded {
                let allAttachmentsAreUploaded = message.attachments.filter { $0.localState != .uploaded }.isEmpty
                // We only want to make a message to be resent when it is in failed state
                // If we did not check the state, when editing a message, it would resend an existing message
                if allAttachmentsAreUploaded && message.localMessageState == .sendingFailed {
                    message.localMessageState = .pendingSend
                }
            }
            
            // If attachment failed upload, mark message as failed
            if newState == .uploadingFailed {
                message.localMessageState = .sendingFailed
            }

            if var uploadedAttachment = uploadedAttachment {
                self?.updateRemoteUrl(of: &uploadedAttachment)
                if let processedAttachment = self?.attachmentPostProcessor?.process(uploadedAttachment: uploadedAttachment) {
                    uploadedAttachment = processedAttachment
                }
                attachmentDTO.data = uploadedAttachment.attachment.payload
                self?.removeDataFromLocalStorage(for: attachmentId)
            }
        }, completion: {
            if let error = $0 {
                log.error("[ATTACHMENT_UPLOAD] state=local_state_persist_failed \(PrivacySafeLogMetadata.errorFields(error))")
            }
            completion()
        })
    }

    /// Update the remote url for each attachment payload type. Every other payload
    /// update should be handled by the ``Uploader``.
    private func updateRemoteUrl(of uploadedAttachment: inout UploadedAttachment) {
        var attachment = uploadedAttachment.attachment

        attachmentUpdater.update(&attachment, forPayload: ImageAttachmentPayload.self) { payload in
            payload.imageURL = uploadedAttachment.remoteURL
        }

        attachmentUpdater.update(&attachment, forPayload: VideoAttachmentPayload.self) { payload in
            payload.videoURL = uploadedAttachment.remoteURL
            payload.thumbnailURL = uploadedAttachment.thumbnailURL
        }

        attachmentUpdater.update(&attachment, forPayload: AudioAttachmentPayload.self) { payload in
            payload.audioURL = uploadedAttachment.remoteURL
        }

        attachmentUpdater.update(&attachment, forPayload: FileAttachmentPayload.self) { payload in
            payload.assetURL = uploadedAttachment.remoteURL
        }

        attachmentUpdater.update(&attachment, forPayload: VoiceRecordingAttachmentPayload.self) { payload in
            payload.voiceRecordingURL = uploadedAttachment.remoteURL
        }

        uploadedAttachment.attachment = attachment
    }

    private func removeDataFromLocalStorage(for attachmentId: AttachmentId) {
        database.write { [weak attachmentStorage] session in
            guard let attachmentLocalURL = session.attachment(id: attachmentId)?.localURL else { return }
            attachmentStorage?.removeAttachment(at: attachmentLocalURL)
        }
    }

    // Video thumb helper
    private func generateThumbnailForAsset(with url: URL, completion: @escaping (Result<UIImage, Error>) -> Void) {
        let asset = AVURLAsset(url: url)
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        let frameTime = CMTime(seconds: 0.1, preferredTimescale: 600)

        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.generateCGImagesAsynchronously(forTimes: [.init(time: frameTime)]) { _, image, _, _, error in
            let result: Result<UIImage, Error>
            if let thumbnail = image {
                result = .success(.init(cgImage: thumbnail))
            } else if let thumbnail = UIImage(systemName: "questionmark.video") {
                // place default thumbnail
                result = .success(thumbnail)
            } else {
                result = .failure(ClientError("Failed to generate thumbnail"))
            }
            completion(result)
        }
    }

    private func temporaryLocalFileUrl(of image: UIImage) throws -> URL? {
        guard let imageData = image.jpegData(compressionQuality: 1.0) else { return nil }
        let imageName = "\(UUID().uuidString).jpg"
        let documentDirectory = NSTemporaryDirectory()
        let localPath = documentDirectory.appending(imageName)
        let photoURL = URL(fileURLWithPath: localPath)
        try imageData.write(to: photoURL)
        return photoURL
    }
}

private extension Array where Element == ListChange<AttachmentDTO> {
    var attachmentIDs: [AttachmentId] {
        compactMap {
            switch $0 {
            case let .insert(dto, _), let .update(dto, _):
                return dto.attachmentID
            case .move, .remove:
                return nil
            }
        }
    }
}

final class AttachmentStorage {
    enum Constants {
        static let path = "LocalAttachments"
    }

    private let fileManager: FileManager
    private let baseURL: URL
    private let legacyBaseURL: URL

    init(fileManager: FileManager = .default, baseURL: URL? = nil) {
        self.fileManager = fileManager
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        self.legacyBaseURL = documentsURL.appendingPathComponent(Constants.path)
        self.baseURL = baseURL ?? self.legacyBaseURL
        do {
            try fileManager.createDirectory(at: self.baseURL, withIntermediateDirectories: true)
        } catch {
            log.error("[ATTACHMENT_STORAGE] state=directory_create_failed \(PrivacySafeLogMetadata.errorFields(error))")
        }
    }

    /// Since iOS 8, we cannot use absolute paths to access resources because the intermediate folders can change between sessions/app runs. The content of it, when
    /// using `.documentsDirectory`, is stable though.
    /// Because of that, if the file is already in our storage, the only thing we will do is to return a fresh and valid url to access it.
    func storeAttachment(id: AttachmentId, temporaryURL: URL) throws -> URL {
        let sandboxedURL = sandboxedURL(for: id, temporaryURL: temporaryURL)

        // If the attachment is already sandboxed, return it.
        if fileExists(at: sandboxedURL) {
            return sandboxedURL
        }

        if let type = try? temporaryURL.resourceValues(forKeys: [.contentTypeKey]).contentType,
           type.conforms(to: .heic), let data = try? Data(contentsOf: temporaryURL),
           let image = UIImage(data: data),
           let jpegData = image.jpegData(compressionQuality: 1.0) {
            try jpegData.write(to: sandboxedURL)
        } else {
            try Data(contentsOf: temporaryURL).write(to: sandboxedURL)
        }
        return sandboxedURL
    }

    /// E2EE source material must retain the original bytes and must not be loaded as one `Data`.
    /// Photos assets use `PHAssetResourceManager`; file/item-provider inputs use this streaming
    /// filesystem copy before the temporary provider URL can disappear.
    @discardableResult
    func storeAttachmentPreservingOriginal(id: AttachmentId, temporaryURL: URL) throws -> URL {
        let destination = sandboxedURL(for: id, temporaryURL: temporaryURL)
        if fileExists(at: destination) { return destination }
        let partial = partialURL(for: destination)
        try? fileManager.removeItem(at: partial)
        do {
            try fileManager.copyItem(at: temporaryURL, to: partial)
            try promotePreparedSource(partial, to: destination)
        } catch {
            try? fileManager.removeItem(at: partial)
            throw error
        }
        return destination
    }

    func partialURL(for destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".partial")
    }

    func promotePreparedSource(_ partial: URL, to destination: URL) throws {
        if fileExists(at: destination) {
            try? fileManager.removeItem(at: partial)
            return
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutablePartial = partial
        try mutablePartial.setResourceValues(values)
#if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: partial.path
        )
#endif
        try fileManager.moveItem(at: partial, to: destination)
    }

    func sandboxedURL(for id: AttachmentId, temporaryURL: URL) -> URL {
        // The file name should be composed by the id of the attachment so that it is unique.
        let fileExtension = temporaryURL.pathExtension
        let attachmentId = [id.cid.rawValue, id.messageId, String(id.index)].joined(separator: "-")
        let fileId = fileExtension.isEmpty ? attachmentId : "\(attachmentId).\(fileExtension)"
        let sandboxedURL = baseURL.appendingPathComponent(fileId)
        if !fileExists(at: sandboxedURL), baseURL != legacyBaseURL {
            let legacyURL = legacyBaseURL.appendingPathComponent(fileId)
            if fileExists(at: legacyURL) {
                return legacyURL
            }
        }
        return sandboxedURL
    }

    func removeAttachment(at localURL: URL) {
        guard fileExists(at: localURL) else { return }
        do {
            try fileManager.removeItem(at: localURL)
        } catch {
            log.info(
                "[ATTACHMENT_STORAGE] stage=cleanup state=failed " +
                "error_type=\(String(reflecting: type(of: error)))"
            )
        }
    }

    func fileExists(at url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }
}
