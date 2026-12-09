//
// Copyright 2025 Ermis Inc.
//

import ErmisChat
import UIKit

/// The delegate used `GalleryAttachmentViewInjector` to communicate user interactions.
public protocol GalleryContentViewDelegate: MessageContentViewDelegate {
    /// Called when the user taps on one of the attachment previews.
    func galleryMessageContentView(
        at indexPath: IndexPath?,
        didTapAttachmentPreview attachmentId: AttachmentId,
        previews: [GalleryItemPreview]
    )

    /// Called when action button is clicked for uploading attachment.
    func galleryMessageContentView(
        at indexPath: IndexPath?,
        didTakeActionOnUploadingAttachment attachmentId: AttachmentId
    )
}

/// The type used to show an media gallery in `MessageContentView`.
open class GalleryAttachmentViewInjector: CustomCellViewInjector {
    public override var customView: UIView {
        return galleryView
    }
    /// A gallery which shows attachment previews.
    open private(set) lazy var galleryView: MessageGalleryView = contentView
        .components
        .galleryView.init()
        .withoutAutoresizingMaskConstraints

    /// A gallery view width / height default ratio
    open var galleryViewDefaultAspectRatio: CGFloat {
        return 1.32
    }

    /// A min gallery aspect ratio value, nil value is same as don't set min ratio.
    open var minGalleryAspectRatio: CGFloat? {
        return 0.67
    }

    /// A gallery view width * height ratio.
    ///
    /// If `nil` is returned, aspect ratio will not be applied and gallery view will
    /// aspect ratio will depend on internal constraints.
    ///
    public private(set) var galleryViewAspectRatio: CGFloat?

    open var galleryViewSizeRatioConstraint: NSLayoutConstraint?

    private struct RenderedMediaItemSignature: Equatable {
        let id: AttachmentId
        let remoteURL: URL?
        let isVideo: Bool
        let hasThumbnailData: Bool
        let uploadingState: AttachmentUploadingState?
    }

    private struct RenderedMediaSignature: Equatable {
        let totalCount: Int
        let items: [RenderedMediaItemSignature]
    }

    private var lastRenderedMediaSignature: RenderedMediaSignature?

    open override func contentViewDidLayout(options: MessageLayoutOptions) {
        super.contentViewDidLayout(options: options)
        contentView.bubbleView?.clipsToBounds = true

        let ratio = galleryViewAspectRatio ?? galleryViewDefaultAspectRatio
        galleryViewSizeRatioConstraint = galleryView
            .widthAnchor
            .pin(equalTo: galleryView.heightAnchor, multiplier: ratio)
        galleryViewSizeRatioConstraint?.isActive = true
    }

    open override func contentViewContentDidChanged() {
        super.contentViewContentDidChanged()
        let videos = attachments(payloadType: VideoAttachmentPayload.self)
        let images = attachments(payloadType: ImageAttachmentPayload.self)
        let totalMediaCount = videos.count + images.count
        if totalMediaCount == 1, let image = images.first {
            galleryViewAspectRatio = ratioValue(for: image)
        } else {
            galleryViewAspectRatio = galleryViewDefaultAspectRatio
        }
        updateGalleryViewRatio()
        // Only instantiate preview views for the visible timeline grid slots (e.g. max 9 on
        // `ErmisMessageGalleryView`); `GalleryViewController` resolves all message media items
        // on demand when opened so 50-item messages stay fast and low-memory in the timeline.
        let maxVisible = max(0, galleryView.maxVisibleItems)
        let visibleVideos = Array(videos.prefix(maxVisible))
        let remainingSlots = max(0, maxVisible - visibleVideos.count)
        let visibleImages = Array(images.prefix(remainingSlots))
        let signature = RenderedMediaSignature(
            totalCount: totalMediaCount,
            items: visibleVideos.map {
                RenderedMediaItemSignature(
                    id: $0.id,
                    remoteURL: $0.videoURL,
                    isVideo: true,
                    hasThumbnailData: $0.thumbnailData != nil,
                    uploadingState: $0.uploadingState
                )
            } + visibleImages.map {
                RenderedMediaItemSignature(
                    id: $0.id,
                    remoteURL: $0.imageURL,
                    isVideo: false,
                    hasThumbnailData: $0.thumbnailData != nil,
                    uploadingState: $0.uploadingState
                )
            }
        )
        if lastRenderedMediaSignature == signature,
           galleryView.content.count == signature.items.count,
           galleryView.totalItemsCount == totalMediaCount {
            return
        }
        lastRenderedMediaSignature = signature
        galleryView.totalItemsCount = totalMediaCount
        galleryView.content = visibleVideos.map(preview) + visibleImages.map(preview)
    }

    /// Is invoked when attachment preview is tapped.
    /// - Parameter id: Attachment identifier.
    open func handleTapOnAttachment(with id: AttachmentId) {
        delegate?.galleryMessageContentView(
            at: contentView.indexPath?(),
            didTapAttachmentPreview: id,
            previews: galleryView.content.compactMap { $0 as? GalleryItemPreview }
        )
    }

    /// Is invoked when action button on attachment uploading overlay is tapped.
    /// - Parameter id: Attachment identifier.
    open func handleUploadingAttachmentAction(_ attachmentId: AttachmentId) {
        delegate?.galleryMessageContentView(
            at: contentView.indexPath?(),
            didTakeActionOnUploadingAttachment: attachmentId
        )
    }

    open override func contentViewDidPrepareForReuse() {
        super.contentViewDidPrepareForReuse()
        lastRenderedMediaSignature = nil
        galleryView.totalItemsCount = nil
        galleryView.content = []
        contentView.content = nil
    }

    /// Get width/height ratio of image attachment.
    /// - Parameter attachment: The image message attachemnts.
    /// - Returns The width/height ratio value of input attachment.
    ///
    open func ratioValue(for attachment: MessageAttachment<ImageAttachmentPayload>) -> CGFloat {
        guard let width = attachment.originalWidth,
              width != 0,
              let height = attachment.originalHeight,
              height != 0 else {
            return galleryViewDefaultAspectRatio
        }
        let ratio = CGFloat(width) / CGFloat(height)
        if let minGalleryAspectRatio {
            return max(ratio, minGalleryAspectRatio)
        }
        return ratio
    }

    /// Update current gallery view ratio constraint.
    open func updateGalleryViewRatio() {
        if galleryViewSizeRatioConstraint?.multiplier != galleryViewAspectRatio {
            if let existing = galleryViewSizeRatioConstraint {
                NSLayoutConstraint.deactivate([existing])
            }
            galleryViewSizeRatioConstraint = galleryView
                .widthAnchor
                .pin(equalTo: galleryView.heightAnchor, multiplier: galleryViewAspectRatio ?? galleryViewDefaultAspectRatio)
            galleryViewSizeRatioConstraint?.isActive = true
        }
    }
}

private extension GalleryAttachmentViewInjector {
    var delegate: GalleryContentViewDelegate? {
        contentView.delegate as? GalleryContentViewDelegate
    }

    func preview(for videoAttachment: MessageVideoAttachment) -> UIView {
        let preview = contentView
            .components
            .videoAttachmentGalleryPreview
            .init()
            .withoutAutoresizingMaskConstraints

        preview.didTapOnAttachment = { [weak self] in
            self?.handleTapOnAttachment(with: $0.id)
        }

        preview.didTapOnUploadingActionButton = { [weak self] in
            self?.handleUploadingAttachmentAction($0.id)
        }

        preview.content = videoAttachment

        return preview
    }

    func preview(for imageAttachment: MessageImageAttachment) -> UIView {
        // Gif preview
        if imageAttachment.isGif {
            let preview = contentView
                .components
                .gifImageAttachmentGalleryPreview
                .init()
                .withoutAutoresizingMaskConstraints

            preview.didTapOnAttachment = { [weak self] in
                self?.handleTapOnAttachment(with: $0.id)
            }

            preview.didTapOnUploadingActionButton = { [weak self] in
                self?.handleUploadingAttachmentAction($0.id)
            }

            preview.content = imageAttachment
            return preview
        }
        // Image preview
        let preview = contentView
            .components
            .imageAttachmentGalleryPreview
            .init()
            .withoutAutoresizingMaskConstraints

        preview.didTapOnAttachment = { [weak self] in
            self?.handleTapOnAttachment(with: $0.id)
        }

        preview.didTapOnUploadingActionButton = { [weak self] in
            self?.handleUploadingAttachmentAction($0.id)
        }

        preview.content = imageAttachment

        return preview
    }
}
