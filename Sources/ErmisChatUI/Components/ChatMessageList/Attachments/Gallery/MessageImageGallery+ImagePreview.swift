//
// Copyright 2025 Ermis Inc.
//

import ErmisChat
import UIKit

/// The type preview should conform to in order the gallery can be shown from it.
public protocol GalleryItemPreview {
    /// Attachment identifier.
    var attachmentId: AttachmentId? { get }

    /// `UIImageView` that is displayed the attachment preview.
    var imageView: UIImageView { get }
}

extension MessageGalleryView {
    @objc(MessageGalleryViewImagePreview)
    open class ImagePreview: _View, UIProvider, GalleryItemPreview {
        public var content: MessageImageAttachment? {
            didSet { updateContentIfNeeded() }
        }

        public var attachmentId: AttachmentId? {
            content?.id
        }

        private lazy var gifLoadingHandler = SwiftyGifLoadingHandler()

        public var didTapOnAttachment: ((MessageImageAttachment) -> Void)?
        public var didTapOnUploadingActionButton: ((MessageImageAttachment) -> Void)?

        private weak var imageTask: Cancellable? {
            didSet { oldValue?.cancel() }
        }

        private var e2eePreviewObserver: NSObjectProtocol? {
            didSet {
                if let oldValue {
                    NotificationCenter.default.removeObserver(oldValue)
                }
            }
        }

        private var e2eePreviewFailureObserver: NSObjectProtocol? {
            didSet {
                if let oldValue {
                    NotificationCenter.default.removeObserver(oldValue)
                }
            }
        }

        // MARK: - Subviews

        public private(set) lazy var imageView: UIImageView = {
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFill
            imageView.layer.masksToBounds = true
            imageView.clipsToBounds = true
            return imageView
                .withoutAutoresizingMaskConstraints
                .withAccessibilityIdentifier(identifier: "imageView")
        }()

        public private(set) lazy var loadingIndicator = components
            .loadingIndicator
            .init()
            .withoutAutoresizingMaskConstraints
            .withAccessibilityIdentifier(identifier: "loadingIndicator")

        public private(set) lazy var uploadingOverlay = components
            .uploadingOverlayView
            .init()
            .withoutAutoresizingMaskConstraints
            .withAccessibilityIdentifier(identifier: "uploadingOverlay")

        // MARK: - Overrides

        override open func setUpTheme() {
            super.setUpTheme()
            imageView.backgroundColor = theme.colors.surface
        }

        override open func setUp() {
            super.setUp()
            let tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(didTapOnAttachment(_:)))
            addGestureRecognizer(tapRecognizer)

            uploadingOverlay.didTapActionButton = { [weak self] in
                guard let self = self, let attachment = self.content else { return }

                self.didTapOnUploadingActionButton?(attachment)
            }
        }

        override open func setUpUI() {
            embed(imageView)
            embed(uploadingOverlay)

            addSubview(loadingIndicator)
            loadingIndicator.centerYAnchor.pin(equalTo: centerYAnchor).isActive = true
            loadingIndicator.centerXAnchor.pin(equalTo: centerXAnchor).isActive = true
        }

        override open func contentDidChanged() {
            super.contentDidChanged()
            e2eePreviewObserver = nil
            e2eePreviewFailureObserver = nil
            let attachment = content

            guard let attachment else {
                imageView.currentImageLoadingTask?.cancel()
                imageTask = nil
                imageView.image = nil
                loadingIndicator.isVisible = false
                uploadingOverlay.content = nil
                uploadingOverlay.isVisible = false
                return
            }

            if let thumbData = attachment.thumbnailData, let thumbImage = UIImage(data: thumbData) {
                imageView.currentImageLoadingTask?.cancel()
                imageView.image = thumbImage
                loadingIndicator.isVisible = false
            } else if attachment.payload.imageURL.scheme?.lowercased() == "ermis-e2ee-attachment" {
                let opaqueURL = attachment.payload.imageURL
                imageView.currentImageLoadingTask?.cancel()
                if let cachedData = E2eeAttachmentPreviewCache.shared.data(forOpaqueURL: opaqueURL),
                   let cachedImage = UIImage(data: cachedData) {
                    imageView.image = cachedImage
                    loadingIndicator.isVisible = false
                } else {
                    imageView.image = nil
                    loadingIndicator.isVisible = true
                    observeE2eePreviewHydration(for: opaqueURL)
                    E2eeAttachmentPreviewCache.shared.requestPreviewIfNeeded(
                        for: attachment.id,
                        opaqueURL: opaqueURL
                    )
                }
            } else {
                loadingIndicator.isVisible = true
                imageTask = sharedComponents.imageLoader.loadImage(
                    into: imageView,
                    from: attachment.payload,
                    maxResolutionInPixels: components.imageAttachmentMaxPixels
                ) { [weak self] _ in
                    self?.loadingIndicator.isVisible = false
                    self?.imageTask = nil
                }
            }

            uploadingOverlay.content = content?.uploadingState
            uploadingOverlay.isVisible = attachment.uploadingState != nil
        }

        private func observeE2eePreviewHydration(for opaqueURL: URL) {
            let expectedAttachmentId = E2eeAttachmentPreviewCache.opaqueAttachmentId(from: opaqueURL)
            e2eePreviewObserver = NotificationCenter.default.addObserver(
                forName: E2eeAttachmentPreviewCache.didInsertPreviewNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let apply = { [weak self] in
                    guard let self, self.content?.payload.imageURL == opaqueURL else { return }
                    if let expectedAttachmentId,
                       let notifiedAttachmentId = notification.userInfo?[E2eeAttachmentPreviewCache.attachmentIdUserInfoKey] as? String,
                       notifiedAttachmentId != expectedAttachmentId {
                        return
                    }
                    guard let cachedData = E2eeAttachmentPreviewCache.shared.data(forOpaqueURL: opaqueURL),
                          let cachedImage = UIImage(data: cachedData) else { return }
                    self.imageView.image = cachedImage
                    self.loadingIndicator.isVisible = false
                    self.e2eePreviewObserver = nil
                    self.e2eePreviewFailureObserver = nil
                }
                if Thread.isMainThread {
                    apply()
                } else {
                    DispatchQueue.main.async(execute: apply)
                }
            }
            e2eePreviewFailureObserver = NotificationCenter.default.addObserver(
                forName: E2eeAttachmentPreviewCache.didFailPreviewNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let applyFailure = { [weak self] in
                    guard let self, self.content?.payload.imageURL == opaqueURL else { return }
                    if let expectedAttachmentId,
                       let notifiedAttachmentId = notification.userInfo?[E2eeAttachmentPreviewCache.attachmentIdUserInfoKey] as? String,
                       notifiedAttachmentId != expectedAttachmentId {
                        return
                    }
                    self.loadingIndicator.isVisible = false
                    self.e2eePreviewFailureObserver = nil
                }
                if Thread.isMainThread {
                    applyFailure()
                } else {
                    DispatchQueue.main.async(execute: applyFailure)
                }
            }
        }

        // MARK: - Actions

        @objc open func didTapOnAttachment(_ recognizer: UITapGestureRecognizer) {
            guard let attachment = content else { return }
            didTapOnAttachment?(attachment)
        }

        // MARK: - Init & Deinit

        deinit {
            e2eePreviewObserver = nil
            e2eePreviewFailureObserver = nil
            imageTask?.cancel()
            imageView.image = nil
        }
    }
}

extension MessageGalleryView {
    @objc(MessageGalleryViewGifImagePreview)
    open class GifImagePreview: _View, UIProvider, GalleryItemPreview {
        public var content: MessageImageAttachment? {
            didSet { 
                let isDifferentImage = oldValue?.imageURL != content?.imageURL
                guard hasFailed || isDifferentImage else { return }
                updateContentIfNeeded()
            }
        }

        private var gifLoadingHandler = SwiftyGifLoadingHandler()

        public var attachmentId: AttachmentId? {
            content?.id
        }

        public private(set) var hasFailed = false

        public var didTapOnAttachment: ((MessageImageAttachment) -> Void)?
        public var didTapOnUploadingActionButton: ((MessageImageAttachment) -> Void)?

        private weak var imageTask: Cancellable? {
            didSet { oldValue?.cancel() }
        }

        // MARK: - Subviews

        public private(set) lazy var imageView: UIImageView = {
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFill
            imageView.layer.masksToBounds = true
            return imageView
                .withoutAutoresizingMaskConstraints
                .withAccessibilityIdentifier(identifier: "imageView")
        }()

        public private(set) lazy var loadingIndicator = components
            .loadingIndicator
            .init()
            .withoutAutoresizingMaskConstraints
            .withAccessibilityIdentifier(identifier: "loadingIndicator")

        public private(set) lazy var uploadingOverlay = components
            .uploadingOverlayView
            .init()
            .withoutAutoresizingMaskConstraints
            .withAccessibilityIdentifier(identifier: "uploadingOverlay")

        // MARK: - Overrides

        override open func setUpTheme() {
            super.setUpTheme()
            imageView.backgroundColor = theme.colors.surface
        }

        override open func setUp() {
            super.setUp()

            gifLoadingHandler.didFail = { [weak self] _ in
                self?.hasFailed = true
                self?.imageTask = nil
            }

            gifLoadingHandler.didSucceed = { [weak self] in
                self?.hasFailed = false
                self?.imageTask = nil
            }

            imageView.delegate = gifLoadingHandler

            let tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(didTapOnAttachment(_:)))
            addGestureRecognizer(tapRecognizer)

            uploadingOverlay.didTapActionButton = { [weak self] in
                guard let self = self, let attachment = self.content else { return }

                self.didTapOnUploadingActionButton?(attachment)
            }
        }

        override open func setUpUI() {
            embed(imageView)
            embed(uploadingOverlay)
        }

        override open func contentDidChanged() {
            super.contentDidChanged()

            let attachment = content

            if let url = content?.imageURL {
                imageTask = imageView.setGifFromURL(url, customLoader: loadingIndicator)
            }

            uploadingOverlay.content = content?.uploadingState
            uploadingOverlay.isVisible = attachment?.uploadingState != nil
        }

        // MARK: - Actions

        @objc open func didTapOnAttachment(_ recognizer: UITapGestureRecognizer) {
            guard let attachment = content else { return }
            didTapOnAttachment?(attachment)
        }

        // MARK: - Init & Deinit

        deinit {
            imageTask?.cancel()
        }
    }
}

extension MessageGalleryView {
    class SwiftyGifLoadingHandler: SwiftyGifDelegate {
        var didFail: (Error?) -> Void = { _ in }
        var didSucceed: () -> Void = {}

        func gifDidStart(sender: UIImageView) {
            didSucceed()
        }

        func gifURLDidFail(sender: UIImageView, url: URL, error: Error?) {
            didFail(error)
        }
    }
}
