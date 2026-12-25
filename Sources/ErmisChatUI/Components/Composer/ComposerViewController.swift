//
// Copyright 2025 Ermis Inc.
//

import AVFoundation
import Foundation
import ErmisChat
import UIKit
import PhotosUI
import UniformTypeIdentifiers

struct ComposerDraftPersistenceGate {
    private(set) var submittedRevision: UInt64?

    mutating func begin(revision: UInt64) -> Bool {
        guard submittedRevision == nil else { return false }
        submittedRevision = revision
        return true
    }

    mutating func updateSubmittedRevision(_ revision: UInt64) {
        guard submittedRevision != nil else { return }
        submittedRevision = revision
    }

    mutating func complete(succeeded: Bool, currentRevision: UInt64) -> Bool {
        guard let submittedRevision else { return false }
        self.submittedRevision = nil
        return succeeded && submittedRevision == currentRevision
    }
}

struct ComposerAttachmentSizePolicy {
    static func maximumSize(
        standardLimit: Int64,
        e2eeLimit: Int64,
        isE2ee: Bool
    ) -> Int64 {
        isE2ee ? e2eeLimit : standardLimit
    }
}

struct ComposerPhotoPickerVideoSource {
    /// `AttachmentQueueUploader` recognizes this opaque path and resolves the actual PHAsset
    /// after the optimistic message is durable. No provider-owned video bytes need to be loaded
    /// into composer memory or copied before the user taps Send.
    static func placeholderURL(fileName: String) -> URL {
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("photospicker", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(safeName.isEmpty ? "video.mov" : safeName)
    }
}

enum ComposerDocumentVideoRouting {
    /// Extensions are deliberately broader than AVFoundation's native playback matrix. They only
    /// decide whether Files should offer "Send as video"; the selected bytes still have to pass
    /// the runtime AVAsset probe before they can enter the video/preview lane.
    private static let candidateExtensions: Set<String> = [
        "3g2", "3gp", "avi", "flv", "h264", "h265", "hevc", "m2ts", "m4v",
        "mkv", "mov", "mp4", "mpeg", "mpg", "mts", "ogv", "ts", "webm", "wmv"
    ]

    static func isVideoCandidate(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if candidateExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext), type.conforms(to: .movie) { return true }
        if let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
           values.contentType?.conforms(to: .movie) == true {
            return true
        }
        return false
    }

    static func isNativelyPlayable(_ url: URL, timeout: TimeInterval = 10) async -> Bool {
        await withCheckedContinuation { continuation in
            let asset = AVURLAsset(url: url)
            let gate = ComposerDocumentVideoProbeGate(continuation)
            let keys = ["playable", "tracks"]
            asset.loadValuesAsynchronously(forKeys: keys) {
                var playableError: NSError?
                var tracksError: NSError?
                let playableLoaded = asset.statusOfValue(
                    forKey: "playable",
                    error: &playableError
                ) == .loaded
                let tracksLoaded = asset.statusOfValue(
                    forKey: "tracks",
                    error: &tracksError
                ) == .loaded
                gate.resolve(
                    playableLoaded
                        && tracksLoaded
                        && asset.isPlayable
                        && !asset.tracks(withMediaType: .video).isEmpty
                )
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                asset.cancelLoading()
                gate.resolve(false)
            }
        }
    }
}

private final class ComposerDocumentVideoProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resolve(_ value: Bool) {
        let continuation = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: value)
    }
}

private struct ComposerPhotoAssetMetadata {
    let duration: TimeInterval
    let width: Int
    let height: Int
    let fileSize: Int64
    let fileName: String
}

private enum ComposerPhotoLibraryLookup {
    static func metadata(assetId: String) async throws -> ComposerPhotoAssetMetadata {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                autoreleasepool {
                    let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
                    guard let asset = assets.firstObject,
                          let resource = PHAssetResource.assetResources(for: asset).first else {
                        continuation.resume(
                            throwing: ClientError.Unexpected("Can't load Photos asset metadata")
                        )
                        return
                    }
                    let rawSize = resource.value(forKey: "fileSize") as? CLong ?? 0
                    continuation.resume(
                        returning: ComposerPhotoAssetMetadata(
                            duration: asset.duration,
                            width: asset.pixelWidth,
                            height: asset.pixelHeight,
                            fileSize: Int64(bitPattern: UInt64(rawSize)),
                            fileName: normalizedFileName(resource.originalFilename)
                        )
                    )
                }
            }
        }
    }

    static func unavailableAssetIds(_ assetIds: [String]) async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                autoreleasepool {
                    var unavailable = assetIds
                    let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIds, options: nil)
                    assets.enumerateObjects { asset, _, _ in
                        unavailable.removeAll { $0 == asset.localIdentifier }
                    }
                    continuation.resume(returning: unavailable)
                }
            }
        }
    }

    private static func normalizedFileName(_ original: String) -> String {
        guard original.lowercased().hasSuffix(".heic") else { return original }
        return String(original.dropLast(4)) + "jpg"
    }
}

private final class ComposerThumbnailContinuation {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UIImage?, Never>?

    init(_ continuation: CheckedContinuation<UIImage?, Never>) {
        self.continuation = continuation
    }

    func resolve(_ image: UIImage?) {
        let continuation = lock.withLock { () -> CheckedContinuation<UIImage?, Never>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: image)
    }
}

/// Pure count-limit policy shared by composer picker/paste/file/send admission paths.
public enum ComposerAttachmentCountPolicy {
    public static let defaultMaxAttachmentsPerMessage = 50

    public static func userAttachmentCount(in attachments: [AnyAttachmentPayload]) -> Int {
        attachments.filter { $0.type != .linkPreview }.count
    }

    public static func remainingSlots(existingCount: Int, maxAttachments: Int) -> Int {
        max(0, max(1, maxAttachments) - max(0, existingCount))
    }

    public static func canAccept(existingCount: Int, incomingCount: Int, maxAttachments: Int) -> Bool {
        let limit = max(1, maxAttachments)
        return max(0, existingCount) + max(0, incomingCount) <= limit
    }
}

/// The possible errors that can occur in attachment validation
public enum AttachmentValidationError: Error, Equatable {
    /// The size of the attachment exceeds the max file size
    case maxFileSizeExceeded
    /// Adding the attachment(s) would exceed the max attachments per message limit
    case maxAttachmentCountExceeded(limit: Int)

    internal static var fileSizeMaxLimitFallback: Int64 = 2_147_287_040
}

public struct LocalAttachmentInfoKey: Hashable, Equatable, RawRepresentable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let assetId: Self = .init(rawValue: "assetId")
    public static let name: Self = .init(rawValue: "name")
    public static let originalImage: Self = .init(rawValue: "originalImage")
    public static let size: Self = .init(rawValue: "size")
    public static let width: Self = .init(rawValue: "width")
    public static let height: Self = .init(rawValue: "height")
    public static let duration: Self = .init(rawValue: "duration")
    public static let waveformData: Self = .init(rawValue: "waveformData")
    public static let thumbnailImage: Self = .init(rawValue: "thumbnailImage")
}

/// The possible composer states. An Enum is not used so it does not cause
/// future breaking changes and is possible to extend with new cases.
public struct ComposerState: RawRepresentable, Equatable {
    public let rawValue: String
    public var description: String { rawValue.uppercased() }

    public init(rawValue: RawValue) {
        self.rawValue = rawValue
    }

    public static var new = ComposerState(rawValue: "new")
    public static var edit = ComposerState(rawValue: "edit")
    public static var quote = ComposerState(rawValue: "quote")
    public static var recording = ComposerState(rawValue: "recording")
    public static var recordingLocked = ComposerState(rawValue: "recordingLocked")
}

/// A view controller that manages the composer view.
open class ComposerViewController: _ViewController,
                                   UIProvider,
                                   UITextViewDelegate,
                                   PHPickerViewControllerDelegate,
                                   UIImagePickerControllerDelegate,
                                   UIDocumentPickerDelegate,
                                   UINavigationControllerDelegate,
                                   UIGestureRecognizerDelegate,
                                   InputTextViewClipboardAttachmentDelegate,
                                   VoiceRecordingDelegate,
                                   StickerListViewControllerDelegate,
                                   ComposerBlockedViewDelegate,
                                   ComposerGuestViewDelegate {
    
    private var restrictedUnlockWorkItem: DispatchWorkItem?

    /// The content of the composer.
    public struct Content {
        /// The text of the input text view.
        public var text: String
        /// The state of the composer.
        public let state: ComposerState
        /// The editing message if the composer is currently editing a message.
        public let editingMessage: ChatMessage?
        /// The quoting message if the composer is currently quoting a message.
        public let quotingMessage: ChatMessage?
        /// The thread parent message if the composer is currently replying in a thread.
        public var threadMessage: ChatMessage?
        /// The attachments of the message.
        public var attachments: [AnyAttachmentPayload]
        /// The url of the sticker content.
        public var stickerUrl: URL?
        /// The mentioned users in the message.
        public var mentionedUsers: Set<ChatUser>
        /// A boolean that check is mention all in the message.
        public var hasMentionedAll: Bool
        /// The command of the message.
        public let command: Command?
        /// The current cooldown time for the Slow mode active on channel.
        public var cooldownTime: Int

        /// A boolean that checks if the message contains any content.
        public var isEmpty: Bool {
            // If there is a command and it doesn't require an arg, content is not empty
            if let command = command, command.args.isEmpty {
                return false
            }
            // All other cases
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        }

        /// A boolean that checks if the composer is replying in a thread
        public var isInsideThread: Bool { threadMessage != nil }
        /// A boolean that checks if the composer recognised already a command.
        public var hasCommand: Bool { command != nil }

        /// A boolean that checks if slow mode is on.
        public var isSlowModeOn: Bool {
            cooldownTime > 0
        }

        /// A boolean that checks if the composer is in voice recording mode.
        public var isVoiceRecording: Bool {
            state == .recording || state == .recordingLocked
        }

        /// A boolean that checks if the message only contains link attachments.
        public var hasOnlyLinkAttachments: Bool {
            let linkAttachmentsCount = attachments.filter { $0.type == .linkPreview }.count
            let onlyContainsLinkAttachments = attachments.count == linkAttachmentsCount
            return onlyContainsLinkAttachments
        }

        public init(
            text: String,
            state: ComposerState,
            editingMessage: ChatMessage?,
            quotingMessage: ChatMessage?,
            threadMessage: ChatMessage?,
            attachments: [AnyAttachmentPayload],
            stickerUrl: URL?,
            mentionedUsers: Set<ChatUser>,
            mentionedAll: Bool,
            command: Command?,
            cooldownTime: Int = 0
        ) {
            self.text = text
            self.state = state
            self.editingMessage = editingMessage
            self.quotingMessage = quotingMessage
            self.threadMessage = threadMessage
            self.attachments = attachments
            self.stickerUrl = stickerUrl
            self.mentionedUsers = mentionedUsers
            self.hasMentionedAll = mentionedAll
            self.command = command
            self.cooldownTime = cooldownTime
        }

        public init(with content: ComposerContent) {
            self.text = content.text
            self.state = ComposerState(rawValue: content.state)
            self.editingMessage = content.editingMessage
            self.quotingMessage = content.quotingMessage
            self.threadMessage = content.threadMessage
            self.attachments = []
            self.mentionedUsers = content.mentionUsers
            self.hasMentionedAll = content.hasMentionAll
            self.command = nil
            self.cooldownTime = 0
        }

        /// Creates a new content struct with all empty data.
        static func initial() -> Content {
            .init(
                text: "",
                state: .new,
                editingMessage: nil,
                quotingMessage: nil,
                threadMessage: nil,
                attachments: [],
                stickerUrl: nil,
                mentionedUsers: [],
                mentionedAll: false,
                command: nil,
                cooldownTime: 0
            )
        }

        /// Resets the current content state and clears the content.
        public mutating func clear() {
            self = .init(
                text: "",
                state: .new,
                editingMessage: nil,
                quotingMessage: nil,
                threadMessage: threadMessage,
                attachments: [],
                stickerUrl: nil,
                mentionedUsers: [],
                mentionedAll: false,
                command: nil,
                cooldownTime: cooldownTime
            )
        }

        /// Sets the content state to editing a message.
        ///
        /// - Parameter message: The message that the composer will edit.
        /// - Returns: New message content for editing a message
        public func editMessage(_ message: ChatMessage) -> Content {
            return .init(
                text: message.text,
                state: .edit,
                editingMessage: message,
                quotingMessage: nil,
                threadMessage: threadMessage,
                attachments: message.allAttachments.toAnyAttachmentPayload(),
                stickerUrl: message.stickerUrl,
                mentionedUsers: message.mentionedUsers,
                mentionedAll: message.mentionedAll,
                command: command,
                cooldownTime: cooldownTime
            )
        }

        /// Sets the content state to quoting a message.
        ///
        /// - Parameter message: The message that the composer will quote.
        /// - Returns: New message content for quoting a message
        public func quoteMessage(_ message: ChatMessage) -> Content {
            return .init(
                text: text,
                state: .quote,
                editingMessage: nil,
                quotingMessage: message,
                threadMessage: threadMessage,
                attachments: attachments,
                stickerUrl: stickerUrl,
                mentionedUsers: mentionedUsers,
                mentionedAll: hasMentionedAll,
                command: command,
                cooldownTime: cooldownTime
            )
        }

        public mutating func addCommand(_ command: Command) {
            self = .init(
                text: "",
                state: state,
                editingMessage: editingMessage,
                quotingMessage: quotingMessage,
                threadMessage: threadMessage,
                attachments: [],
                stickerUrl: nil,
                mentionedUsers: mentionedUsers,
                mentionedAll: hasMentionedAll,
                command: command,
                cooldownTime: cooldownTime
            )
        }

        public mutating func slowMode(cooldown: Int) {
            self = .init(
                text: text,
                state: state,
                editingMessage: editingMessage,
                quotingMessage: quotingMessage,
                threadMessage: threadMessage,
                attachments: attachments,
                stickerUrl: stickerUrl,
                mentionedUsers: mentionedUsers,
                mentionedAll: hasMentionedAll,
                command: command,
                cooldownTime: cooldown
            )
        }

        public mutating func resetSlowMode() {
            self = .init(
                text: text,
                state: state,
                editingMessage: editingMessage,
                quotingMessage: quotingMessage,
                threadMessage: threadMessage,
                attachments: attachments,
                stickerUrl: stickerUrl,
                mentionedUsers: mentionedUsers,
                mentionedAll: hasMentionedAll,
                command: command,
                cooldownTime: 0
            )
        }

        public mutating func recording() {
            self = .init(
                text: text,
                state: .recording,
                editingMessage: editingMessage,
                quotingMessage: quotingMessage,
                threadMessage: threadMessage,
                attachments: attachments,
                stickerUrl: stickerUrl,
                mentionedUsers: mentionedUsers,
                mentionedAll: hasMentionedAll,
                command: command
            )
        }

        public mutating func recordingLocked() {
            self = .init(
                text: text,
                state: .recordingLocked,
                editingMessage: editingMessage,
                quotingMessage: quotingMessage,
                threadMessage: threadMessage,
                attachments: attachments,
                stickerUrl: stickerUrl,
                mentionedUsers: mentionedUsers,
                mentionedAll: hasMentionedAll,
                command: command
            )
        }
    }

    /// The content of the composer.
    private var contentRevision: UInt64 = 0
    private var draftPersistenceGate = ComposerDraftPersistenceGate()
    private var pendingDraftCooldownDuration: Int?

    public var content: Content = .initial() {
        didSet {
            contentRevision &+= 1
            updateContentIfNeeded()
        }
    }

    /// The component responsible for tracking cooldown timing when slow mode is enabled.
    open var cooldownTracker: CooldownTracker = CooldownTracker(timer: ScheduledErmisTimer(interval: 1))

    /// The debouncer to control user searching requests when mentioning users.
    public var userMentionsDebouncer = Debouncer(0.25, queue: .main)

    lazy var linkDetector = TextLinkDetector()

    /// A symbol that is used to recognise when the user is mentioning a user.
    open var mentionSymbol = "@"

    /// A symbol that is used to recognise when the user is typing a command.
    open var commandSymbol = "/"

    /// A Boolean value indicating whether the commands are enabled.
    open var isCommandsEnabled: Bool {
        channelConfig?.commands.isEmpty == false
    }

    /// A Boolean value indicating whether the user mentions are enabled.
    open var isMentionsEnabled: Bool {
        true
    }

    /// A Boolean value indicating whether the attachments are enabled.
    open var isAttachmentsEnabled: Bool {
        channelController?.channel?.canUploadFile ?? true
    }

    /// A Boolean value indicating whether sending message is enabled.
    open var isSendMessageEnabled: Bool {
        channelController?.channel?.canSendMessage ?? true
    }

    /// A Boolean value indicating whether if the message can contain links.
    open var canSendLinks: Bool {
        channelController?.channel?.canSendLink ?? true
    }

    /// A Boolean value indicating whether the current input text contains links.
    open var inputContainsLinks: Bool {
        linkDetector.hasLinks(in: content.text)
    }

    /// A Boolean value indicating whether the current input text contains filter words.
    open var inputContainsFilterKeyword: Bool {
        let text = content.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let filterWords = channelController?.channel?.filterWords,
           filterWords.contains(where: { text.lowercased().contains($0) }) {
            return true
        }
        return false
    }

    /// A Boolean value indicating whether the slowmode should enable.
    open var isSlowModeOn: Bool {
        channelController?.channel?.membership?.memberRole == .member && content.isSlowModeOn
    }

    /// When enabled mentions search users across the entire app instead of searching
    open private(set) lazy var mentionAllAppUsers: Bool = components.mentionAllAppUsers

    /// A controller to search users and that is used to populate the mention suggestions.
    open var userSearchController: UserSearchController!

    /// A controller to search members in a channel and that is used to populate the mention suggestions.
    open var memberListController: ChannelMemberListController?

    /// A controller that manages the channel that the composer is creating content for.
    open var channelController: ChannelController?

    /// The channel config. If it's a new channel, an empty config should be created. (Not yet supported right now)
    public var channelConfig: ChannelConfig? {
        channelController?.channel?.config ?? ChannelConfig()
    }

    var shouldAutoUpdateTextViewContent = true

    /// Information about the user's mention in the current text view.
    var mentionTokens: [MentionToken] = []

    /// The component responsible for mention suggestions.
    open lazy var mentionSuggester = TypingSuggester(
        options: TypingSuggestionOptions(
            symbol: mentionSymbol
        )
    )

    /// The component responsible for autocomplete command suggestions.
    open lazy var commandSuggester = TypingSuggester(
        options: TypingSuggestionOptions(
            symbol: commandSymbol,
            shouldTriggerOnlyAtStart: true
        )
    )

    /// The view controller responsible to managing the VoiceRecording flow.
    open internal(set) lazy var voiceRecordingVC = components
        .voiceRecordingViewController
        .init(composerView: composerView)

    /// The audioPlayer that will be used for the VoiceRecording's playback.
    open var audioPlayer: AudioPlaying? {
        didSet {
            // When the audioPlayer changes to a new instance, forward it to
            // the attachmentsVC and voiceRecordingVC to ensure that all are using
            // the same one.
            attachmentsVC.audioPlayer = audioPlayer
            voiceRecordingVC.audioPlayer = audioPlayer
        }
    }

    open private(set) lazy var composerView: ComposerView = components
        .messageComposerView.init()
        .withoutAutoresizingMaskConstraints

    /// The view that show to hidden `composerView`, for ex: when user is Banned...
    open private(set) lazy var composerDisableView: UIView = UIView()
        .withoutAutoresizingMaskConstraints

    open private(set) lazy var composerBlockedView = components
        .messageComposerBlockedView.init()
        .withoutAutoresizingMaskConstraints

    open private(set) lazy var composerBannedView: UIView = components
        .messageComposerBannedView.init()
        .withoutAutoresizingMaskConstraints

    open private(set) lazy var composerGuestView = components
        .messageComposerGuestView.init()
        .withoutAutoresizingMaskConstraints

    /// The view controller that shows the suggestions when the user is typing.
    open private(set) lazy var suggestionsVC: SuggestionsViewController = components
        .suggestionsVC
        .init()

    /// The view controller that shows the suggestions when the user is typing.
    open private(set) lazy var attachmentsVC: AttachmentsPreviewViewController = components
        .messageComposerAttachmentsVC
        .init()

    open private(set) lazy var alertRouter: AlertsRouter = {
        if let channelVC = parent as? ChannelViewController {
            components.alertsRouter.init(rootViewController: channelVC.messageListVC)
        } else {
            components.alertsRouter.init(rootViewController: self)
        }
    }()

    /// Maximum number of user-selected attachments permitted in a single message.
    open var maxAttachmentsPerMessage: Int {
        max(
            1,
            channelController?.client.config.maxAttachmentsPerMessage
                ?? ComposerAttachmentCountPolicy.defaultMaxAttachmentsPerMessage
        )
    }

    /// Maximum number of Unicode scalar characters permitted in a single message.
    open var maxMessageLength: Int {
        ErmisClientConfig.resolveMaxMessageLength(
            channelLimit: channelController?.channel?.config?.maxMessageLength,
            clientLimit: channelController?.client.config.maxMessageLength
        )
    }

    /// Number of user-selected attachments (excluding link previews) currently staged in the draft.
    open var userAttachmentCount: Int {
        ComposerAttachmentCountPolicy.userAttachmentCount(in: content.attachments)
    }

    /// Remaining attachment slots available before hitting `maxAttachmentsPerMessage`.
    open func remainingAttachmentSlots() -> Int {
        ComposerAttachmentCountPolicy.remainingSlots(
            existingCount: userAttachmentCount,
            maxAttachments: maxAttachmentsPerMessage
        )
    }

    /// Creates a fresh view controller for selecting photo/video attachments.
    /// Reusing a single `PHPickerViewController` retains previously picked assets across
    /// presentations, causing already-sent photos to reappear in the composer tray.
    open func makeMediaPickerVC() -> UIViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = max(1, remainingAttachmentSlots())
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.view.tintColor = theme.colors.primary
        picker.delegate = self
        return picker
    }

    /// The view controller for selecting image attachments.
    open var mediaPickerVC: UIViewController {
        makeMediaPickerVC()
    }

    /// The View Controller for taking a picture.
    open private(set) lazy var cameraVC: UIViewController = {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.modalPresentationStyle = .overFullScreen
        camera.mediaTypes = UIImagePickerController.availableMediaTypes(for: .camera) ?? ["public.image"]
        camera.delegate = self
        return camera
    }()

    /// The view controller for selecting file attachments.
    open private(set) lazy var filePickerVC: UIViewController = {
        let picker = UIDocumentPickerViewController(documentTypes: ["public.item"], in: .import)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        return picker
    }()

    public var textView: InputTextView {
        return composerView.inputMessageView.textView
    }

    /// Returns actions for attachments picker.
    open var photosPickerActions: [UIAlertAction] {
        let showMediaPickerAction = UIAlertAction(
            title: L10n.Composer.Picker.media,
            style: .default,
            handler: { [weak self] _ in self?.showMediaPicker() }
        )

        let showCameraAction = UIAlertAction(
            title: L10n.Composer.Picker.camera,
            style: .default,
            handler: { [weak self] _ in self?.showCamera() }
        )

        let cancelAction = UIAlertAction(
            title: L10n.Composer.Picker.cancel,
            style: .cancel
        )

        let isCameraAvailable = UIImagePickerController.isSourceTypeAvailable(.camera)

        if isCameraAvailable {
            return [showCameraAction, showMediaPickerAction, cancelAction]
        }

        return [showMediaPickerAction, cancelAction]
    }

    override open func setUp() {
        super.setUp()

        textView.delegate = self

        // Set the delegate for handling the pasting of UIImages in the text view
        textView.clipboardAttachmentDelegate = self

        composerView.sendButton.addTarget(self, action: #selector(publishMessage), for: .touchUpInside)
        composerView.confirmButton.addTarget(self, action: #selector(publishMessage), for: .touchUpInside)
        composerView.photoButton.addTarget(self, action: #selector(showPhotoPicker), for: .touchUpInside)
        composerView.stickerButton.addTarget(self, action: #selector(showStickerPicker), for: .touchUpInside)
        composerView.commandsButton.addTarget(self, action: #selector(showAvailableCommands), for: .touchUpInside)
        composerView.dismissButton.addTarget(self, action: #selector(clearContent(sender:)), for: .touchUpInside)
        composerView.composerMenuButton.onMenuItemDidTapped = { [weak self] item in
            self?.onMenuButtonDidSelected(item: item)
        }
        composerView.inputMessageView.clearButton.addTarget(
            self,
            action: #selector(clearContent(sender:)),
            for: .touchUpInside
        )

        let inputMessageViewTapGesture = UITapGestureRecognizer(target: self, action: #selector(inputMessageTextViewDidSelected(sender:)))
        inputMessageViewTapGesture.cancelsTouchesInView = false
        inputMessageViewTapGesture.delegate = self
        composerView.inputMessageView.textView.addGestureRecognizer(inputMessageViewTapGesture)

        channelController?.delegate = self

        setupAttachmentsView()
        setupVoiceRecordingView()

        cooldownTracker.onChange = { [weak self] currentTime in
            guard currentTime != 0 && self?.content.state != .edit else {
                self?.content.resetSlowMode()
                return
            }

            self?.content.slowMode(cooldown: currentTime)
        }

        textView.onLinksChanged = { [weak self] links in
            self?.didChangeLinks(links)
        }
        composerView.linkPreviewView.onClose = { [weak self] in
            self?.dismissLinkPreview()
        }
    }

    override open func setUpUI() {
        super.setUpUI()

        view.addSubview(composerView)
        view.addSubview(composerDisableView)
        composerView.pin(to: view)
        composerDisableView.pin(anchors: [.top, .leading, .trailing],to: view)
        composerDisableView.pin(anchors: [.bottom], to: view.safeAreaLayoutGuide)
    }

    open func setupAttachmentsView() {
        addChildViewController(attachmentsVC, embedIn: composerView.inputMessageView.attachmentsViewContainer)
        attachmentsVC.didTapRemoveItemButton = { [weak self] index in
            guard let self, self.content.state != .edit, self.content.attachments.indices.contains(index) else { return }
            self.content.attachments.remove(at: index)
        }
    }

    open func setupVoiceRecordingView() {
        voiceRecordingVC.delegate = self
        addChild(voiceRecordingVC)
        voiceRecordingVC.didMove(toParent: self)
        voiceRecordingVC.setUp()
    }

    override open func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        
        resumeCurrentCooldown()
    }

    override open func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        updateUnsentContent()
        dismissSuggestions()
    }

    open override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard textView.isFirstResponder, textView.inputView != nil else { return }

        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.textView.resignFirstResponder()
        }) { [weak self] _ in
            self?.showStickerPicker()
        }
    }

    // MARK: Update Content

    override open func contentDidChanged() {
        super.contentDidChanged()

        // Note: The order of the calls is important.
        updateText()
        updateKeystrokeEvents()
        updateTitleLabel()
        updateCommandsButtonVisibility()
        updateConfirmButtonVisibility()
        updateSendButtonVisibility()
        updatePhotoButtonVisibility()
        updateStickerButtonVisibility()
        updateHeaderViewVisibility()
        updateRecordButtonVisibility()
        updateCooldownView()
        updateCooldownViewVisibility()
        updateSendButtonEnabled()
        updateConfirmButtonEnabled()
        updateInputMessageView()
        updateInputMessageViewVisibility()
        updateInputAttachmentsView()
        updateLinkPreview()
        updateBottomContainerVisibility()
        updateLeadingContainerVisibility()
        updateCommandSuggestions()
        updateMentionSuggestions()
        updatePlaceholderLabel()
        updateComposerDisableView()
    }

    open func updateText() {
        guard shouldAutoUpdateTextViewContent else {
            return
        }

        var displayText = content.text

        guard !content.mentionedUsers.isEmpty else {
            if textView.text != displayText {
                // Updating the text unnecessarily makes the caret jump to the end of input
                textView.text = displayText
            }
            return
        }

        if textView.text != displayText {
            // Updating the text unnecessarily makes the caret jump to the end of input
            textView.text = displayText
        }
    }

    open func updateKeystrokeEvents() {
        if !content.isEmpty && channelConfig?.typingEventsEnabled == true,
           UIApplication.shared.applicationState == .active {
            channelController?.sendKeystrokeEvent(parentMessageId: content.threadMessage?.id)
        }
    }

    open func updateMenuButtonVisibility() {
        let textView = composerView.inputMessageView.textView
        Animate {
            let leadingViews = self.composerView.leadingContainer.subviews
            let isNotShrinkInputButton: (UIView) -> Bool = { $0 !== self.composerView.composerMenuButton }
            let isLeadingActionsVisible = leadingViews
                .filter { isNotShrinkInputButton($0) && self.composerView.composerMenuButton.isHidden }
                .filter(\.isHidden).isEmpty
            self.composerView.composerMenuButton.isHidden = self.content.isVoiceRecording || self.content.state == .edit
        }
    }

    open func updateRecordButtonVisibility() {
        guard isSendMessageEnabled && content.editingMessage == nil && !isSlowModeOn else {
            composerView.recordButton.isHidden = true
            return
        }

        let isSendButtonHidden = composerView.sendButton.isHidden
        let isConfirmButtonHidden = composerView.confirmButton.isHidden
        let isVoiceRecordingEnabled = components.isVoiceRecordingEnabled
        Animate {
            switch self.content.state {
            case .new:
                self.composerView.recordButton.isHidden = !isSendButtonHidden || !isVoiceRecordingEnabled || !self.isAttachmentsEnabled
            case .recording:
                self.composerView.recordButton.isHidden = false
            case .recordingLocked:
                self.composerView.recordButton.isHidden = true
            case .quote:
                self.composerView.recordButton.isHidden = !isSendButtonHidden || !isVoiceRecordingEnabled || !self.isAttachmentsEnabled
            case .edit:
                self.composerView.recordButton.isHidden = isConfirmButtonHidden || !self.isAttachmentsEnabled
            default:
                break
            }
        }
    }

    open func updateTitleLabel() {
        switch content.state {
        case .edit:
            composerView.titleLabel.text = L10n.Composer.Title.edit
        case .quote:
            composerView.titleLabel.text = L10n.Composer.Title.reply
        default:
            break
        }
    }

    open func updateCooldownView() {
        composerView.cooldownView.content = .init(cooldown: content.cooldownTime)
    }

    open func updateCooldownViewVisibility() {
        Animate {
            switch self.content.state {
            case .new, .quote:
                self.composerView.cooldownView.isHidden = !self.isSlowModeOn
            case .edit, .recording, .recordingLocked:
                self.composerView.cooldownView.isHidden = true
            default:
                break
            }
        }
    }

    open func updateSendButtonEnabled() {
        composerView.sendButton.isEnabled = (!content.isEmpty) &&
        !self.inputContainsFilterKeyword &&
        (self.canSendLinks || !self.inputContainsLinks) && isSendMessageEnabled
        traceComposerSubmit("controls_updated")
    }

    open func updateConfirmButtonEnabled() {
        composerView.confirmButton.isEnabled = !content.isEmpty
    }

    open func updatePhotoButtonVisibility() {
        guard isSendMessageEnabled else {
            composerView.photoButton.isHidden = true
            return
        }

        let isPhotoButtonHidden = !isAttachmentsEnabled || content.hasCommand || content.editingMessage != nil || !content.isEmpty || content.isVoiceRecording || isSlowModeOn
        Animate {
            self.composerView.photoButton.isHidden = isPhotoButtonHidden
        }
    }

    open func updateStickerButtonVisibility() {
        guard isSendMessageEnabled else {
            composerView.stickerButton.isHidden = true
            return
        }

        let isStickerButtonHidden = !isAttachmentsEnabled || content.hasCommand || content.editingMessage != nil || !content.isEmpty || content.isVoiceRecording || isSlowModeOn
        Animate {
            self.composerView.stickerButton.isHidden = isStickerButtonHidden
        }
    }

    open func updateCommandsButtonVisibility() {
        guard isSendMessageEnabled else {
            composerView.commandsButton.isHidden = true
            return
        }

        let isCommandsButtonHidden = !isCommandsEnabled || content.hasCommand || !composerView.composerMenuButton.isHidden
        Animate {
            self.composerView.commandsButton.isHidden = isCommandsButtonHidden
        }
    }

    open func updateInputMessageView() {
        composerView.inputMessageView.content = .init(
            quotingMessage: content.quotingMessage,
            command: content.command,
            channel: channelController?.channel
        )
        composerView.inputMessageView.isUserInteractionEnabled = isSendMessageEnabled
    }

    open func updateInputMessageViewVisibility() {
        Animate {
            self.composerView.inputMessageView.isHidden = self.content.isVoiceRecording
        }
    }

    open func updateInputAttachmentsView() {
        attachmentsVC.isAttachmentRemovalEnabled = content.state != .edit
        attachmentsVC.content = content.attachments.map {
            if let provider = $0.payload as? AttachmentPreviewProvider {
                return provider
            } else {
                log.warning("""
                Attachment \($0) doesn't conform to the `AttachmentPreviewProvider` protocol. Add the conformance \
                to this protocol to avoid using the attachment preview placeholder in the composer.
                """)
                return DefaultAttachmentPreviewProvider()
            }
        }
        composerView.inputMessageView.attachmentsViewContainer.isHidden = content.attachments.isEmpty
    }

    open func updateLinkPreview() {
        // Since we don't want to show link previews with other attachment types, we dismiss the
        // link preview in case it is being shown and there are other types of attachments in the message.
        if content.hasOnlyLinkAttachments == false {
            dismissLinkPreview()
        }
    }

    open func updateBottomContainerVisibility() {
        Animate {
            self.composerView.bottomContainer.isHidden = !self.content.isInsideThread
        }
    }

    open func updateLeadingContainerVisibility() {
        Animate {
            self.composerView.leadingContainer.isHidden = self.content.isVoiceRecording
        }
    }

    open func updateCommandSuggestions() {
        if isCommandsEnabled, let typingCommand = typingCommand(in: textView) {
            showCommandSuggestions(for: typingCommand)
            return
        }
    }

    open func updateMentionSuggestions() {
        if isMentionsEnabled,
           channelController?.channel?.isDirectMessageChannel == false,
           let (typingMention, mentionRange) = typingMention(in: textView) {
            userMentionsDebouncer.execute { [weak self] in
                self?.showMentionSuggestions(for: typingMention, mentionRange: mentionRange)
            }
            return
        } else {
            userMentionsDebouncer.execute { [weak self] in
                self?.dismissSuggestions()
            }
        }
    }

    open func updatePlaceholderLabel() {
        guard isSendMessageEnabled else {
            textView.placeholderLabel.text = L10n.Composer.Placeholder.messageDisabled
            return
        }

        textView.placeholderLabel.text = isSlowModeOn
        ? L10n.Composer.Placeholder.slowMode
        : L10n.Composer.Placeholder.message
    }

    open func updateConfirmButtonVisibility() {
        guard isSendMessageEnabled else {
            composerView.confirmButton.isHidden = true
            return
        }

        Animate {
            self.composerView.confirmButton.isHidden = self.content.state != .edit
        }
    }

    open func updateSendButtonVisibility() {
        Animate {
            switch self.content.state {
            case .new, .quote:
                self.composerView.sendButton.isHidden = self.isSlowModeOn || self.content.isEmpty
            case .edit, .recording, .recordingLocked:
                self.composerView.sendButton.isHidden = true
            default:
                break
            }
        }
    }

    open func updateHeaderViewVisibility() {
        Animate {
            switch self.content.state {
            case .new, .recording:
                self.composerView.headerView.isHidden = true
            case .edit, .quote, .recordingLocked:
                self.composerView.headerView.isHidden = false
            default:
                break
            }
        }
    }

    open func updateComposerDisableView() {
        restrictedUnlockWorkItem?.cancel()
        restrictedUnlockWorkItem = nil

        let channel = channelController?.channel
        let isBanned = channel?.isCurrentUserBanned == true
        let activeRestricted = !isBanned ? channel?.activeRestrictedMembership : nil
        let isBlocked = channel?.isBlocked == true
        let isGuest = channel?.isGuess == true
        let isDirectChannel = channel?.isDirectMessageChannel == true
        let isDisableComposer = isBanned || activeRestricted != nil || (isBlocked && isDirectChannel) || isGuest

        if isBlocked && isDirectChannel {
            let directUserName = channel?.directUserMembership?.displayName ?? ""
            if let composerBlockedView = composerDisableView.subviews.first as? ComposerBlockedView {
                composerBlockedView.content = directUserName
            } else {
                composerDisableView.subviews.forEach { $0.removeFromSuperview() }
                composerDisableView.embed(composerBlockedView)
                composerBlockedView.content = directUserName
                composerBlockedView.delegate = self
            }

        } else if isBanned {
            if composerDisableView.subviews.first as? ComposerBannedView == nil {
                composerDisableView.subviews.forEach { $0.removeFromSuperview() }
                composerDisableView.embed(composerBannedView)
            }
            if let bannedView = composerBannedView as? ComposerBannedView {
                bannedView.style = .banned
                bannedView.messageText = L10n.ui("ui.you-have-been-banned-from-interacting-in-this-channe")
                bannedView.subtitleText = L10n.ui("ui.composer.banned-subtitle")
            }
        } else if let restrictedMember = activeRestricted {
            if composerDisableView.subviews.first as? ComposerBannedView == nil {
                composerDisableView.subviews.forEach { $0.removeFromSuperview() }
                composerDisableView.embed(composerBannedView)
            }
            if let bannedView = composerBannedView as? ComposerBannedView {
                bannedView.style = .restricted
                bannedView.subtitleText = L10n.ui("ui.composer.restricted-subtitle")
                if restrictedMember.isRestrictedPermanent || restrictedMember.restrictedUntil == nil {
                    bannedView.messageText = L10n.ui("ui.composer.restricted-forever")
                } else if let until = restrictedMember.restrictedUntil {
                    let formatter = DateFormatter()
                    formatter.dateStyle = .short
                    formatter.timeStyle = .short
                    let formatted = formatter.string(from: until)
                    bannedView.messageText = L10n.ui("ui.composer.restricted-until", formatted)
                    let delay = until.timeIntervalSinceNow
                    if delay > 0 && delay < 86400 * 30 {
                        let workItem = DispatchWorkItem { [weak self] in
                            self?.updateComposerDisableView()
                        }
                        restrictedUnlockWorkItem = workItem
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.25, execute: workItem)
                    }
                }
            }
        } else if isGuest {
            if composerDisableView.subviews.first as? ComposerGuestView == nil {
                composerDisableView.subviews.forEach { $0.removeFromSuperview() }
                composerDisableView.embed(composerGuestView)
                composerGuestView.delegate = self
            }
        }

        composerDisableView.isHidden = !isDisableComposer
        if isDisableComposer {
            composerView.inputMessageView.textView.resignFirstResponder()
            view.endEditing(true)
        }
    }

    // MARK: - Actions
    /// Replace the current content with new content from outside.
    func setContent(_ newContent: Content) {
        var newContent = newContent
        let (newText, mentionTokens) = getDisplayMentionContent(from: newContent)
        newContent.text = newText
        self.content = newContent
        self.mentionTokens = mentionTokens
    }

    /// Fixed metadata for distinguishing a missed UI action from local draft persistence or transport.
    /// No channel IDs, text, lengths, UUIDs, credentials or error descriptions are admitted.
    private func traceComposerSubmit(_ stage: String) {
        guard channelController?.isE2eeEnabled == true else { return }
        log.info(
            "mls_composer_submit stage=\(stage) nonempty=\(!content.isEmpty) " +
                "send_enabled=\(composerView.sendButton.isEnabled) send_hidden=\(composerView.sendButton.isHidden) " +
                "draft_pending=\(draftPersistenceGate.submittedRevision != nil)",
            subsystems: .mls
        )
    }

    @objc open func publishMessage() {
        traceComposerSubmit("tap_received")
        if !canSendLinks, inputContainsLinks {
            presentAlert(title: L10n.Composer.LinksDisabled.title,
                         message: L10n.Composer.LinksDisabled.subtitle)
            return
        }

        let text: String
        if let command = content.command {
            text = "/\(command.name) " + content.text
        } else {
            if inputContainsFilterKeyword {
                presentAlert(title: L10n.Composer.Filterwords.contentContainBlockedKeywords)
                return
            }
            text = getMentionContent(from: content.text,
                                     tokens: mentionTokens)
        }

        if ErmisClientConfig.messageCharacterCount(text) > maxMessageLength {
            showMessageExceedsMaxLengthAlert(limit: maxMessageLength)
            return
        }

        if let editingMessage = content.editingMessage {
            for user in content.mentionedUsers {
                if !text.contains(user.mentionString) {
                    content.mentionedUsers.remove(user)
                }
            }

            if !text.contains("@all") {
                content.hasMentionedAll = false
            }

            editMessage(withId: editingMessage.id,
                        newText: text,
                        mentionedUserIds: content.mentionedUsers.map { $0.userId },
                        mentionedAll: content.hasMentionedAll
            )

            channelController?.sendStopTypingEvent()
            content.clear()
            mentionTokens = []
            channelController?.saveComposerUnsentContent(nil)
        } else {
            if userAttachmentCount > maxAttachmentsPerMessage {
                showAttachmentExceedsMaxCountAlert(limit: maxAttachmentsPerMessage)
                return
            }
            // Do not clear the composer until the optimistic message and its stable ID/plaintext
            // are durable. The revision also prevents a delayed completion from erasing text the
            // user entered while Core Data was finishing the previous draft write.
            guard draftPersistenceGate.begin(revision: contentRevision) else {
                traceComposerSubmit("draft_busy")
                return
            }
            traceComposerSubmit("draft_started")
            pendingDraftCooldownDuration = content.hasCommand ? nil : channelController?.channel?.cooldownDuration
            createNewMessage(text: text)
        }
    }

    /// Shows a photo/media picker.
    open func showMediaPicker() {
        guard remainingAttachmentSlots() > 0 else {
            showAttachmentExceedsMaxCountAlert(limit: maxAttachmentsPerMessage)
            return
        }
        PHPhotoLibrary.requestAuthorization { [weak self] status in
            guard let self else {
                return
            }
            DispatchQueue.main.async {
                switch status {
                case .authorized, .limited:
                    guard self.remainingAttachmentSlots() > 0 else {
                        self.showAttachmentExceedsMaxCountAlert(limit: self.maxAttachmentsPerMessage)
                        return
                    }
                    self.present(self.makeMediaPickerVC(), animated: true)
                default:
                    self.showPhotoPermissionDeniedAlert()
                }
            }
        }
    }

    /// Shows a document picker.
    @objc open func showFilePicker() {
        guard remainingAttachmentSlots() > 0 else {
            showAttachmentExceedsMaxCountAlert(limit: maxAttachmentsPerMessage)
            return
        }
        present(filePickerVC, animated: true)
    }

    open func showCamera() {
        guard remainingAttachmentSlots() > 0 else {
            showAttachmentExceedsMaxCountAlert(limit: maxAttachmentsPerMessage)
            return
        }
        present(cameraVC, animated: true)
    }

    private func showPhotoPermissionDeniedAlert() {
        let appDisplayName = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? ""
        let openAppSettingsButton = UIAlertAction(title: L10n.Alert.Actions.ok, style: .default) { _ in
            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
        }
        self.presentAlert(title: L10n.Alert.Title.permissionRequired,
                          message: L10n.Alert.Message.photoLibraryAccessNotgrandted(appDisplayName),
                          actions: [
                            openAppSettingsButton,
                            UIAlertAction(title: L10n.Alert.Actions.cancel, style: .cancel)
                          ])
    }

    open func onMenuButtonDidSelected(item: ComposerMenuItemType) {
        guard content.state != .edit else { return }
        switch item {
        case .location:
            presentAlert(message: "Feature under develop")
        case .file:
            showFilePicker()
        case .poll:
            guard components.isPollsEnabled else { return }
            guard let channelController else { return }
            if channelController.isE2eeEnabled {
                presentAlert(message: L10n.ui("ui.polls-are-not-supported-in-secure-chats-yet"))
                return
            }
            present(UINavigationController(rootViewController: PollViewController(channelController: channelController)), animated: true)
        case .custom(let string):
            // Implement in subclass if want to add custom type button.
            break
        }
    }

    @objc open func showAvailableCommands(sender: UIButton) {
        if suggestionsVC.isPresented {
            dismissSuggestions()
        } else {
            showCommandSuggestions(for: "")
        }
    }

    @objc open func showPhotoPicker(sender: UIButton) {
        guard remainingAttachmentSlots() > 0 else {
            showAttachmentExceedsMaxCountAlert(limit: maxAttachmentsPerMessage)
            return
        }
        let isCameraAvailable = UIImagePickerController.isSourceTypeAvailable(.camera)
        if isCameraAvailable {
            presentAlert(
                message: L10n.Composer.Picker.photoTitle,
                preferredStyle: .actionSheet,
                actions: photosPickerActions,
                sourceView: sender
            )
        } else {
            self.showMediaPicker()
        }
    }

    @objc open func showStickerPicker() {
        // Close input view if needed.
        if textView.inputView != nil {
            textView.inputView = nil
            textView.reloadInputViews()
            return
        }
        guard let client = channelController?.client else {
            return
        }
        let stickerController = client.stickerController()
        let stickerPickerVC = components.stickerList.init()
        stickerPickerVC.controller = stickerController
        stickerPickerVC.delegate = self
        stickerPickerVC.modalPresentationStyle = .pageSheet
        textView.inputView = stickerPickerVC.view
        textView.reloadInputViews()
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
    }

    @objc open func clearContent(sender: UIButton) {
        content.clear()
        mentionTokens = []
    }

    @objc open func inputMessageTextViewDidSelected(sender: UITapGestureRecognizer) {
        if textView.inputView != nil {
            textView.inputView = nil
            textView.reloadInputViews()
        }
    }

    /// Creates a new message and notifies the delegate that a new message was created.
    /// - Parameter text: The text content of the message.
    open func createNewMessage(text: String) {
        guard let channelController, let cid = channelController.cid else {
            completePendingDraftPersistence(succeeded: false)
            return
        }

        // If the user included some mentions via suggestions,
        // but then removed them from text, we should remove them from
        // the content we'll send
        for user in content.mentionedUsers {
            if !text.contains(user.mentionString) {
                content.mentionedUsers.remove(user)
            }
        }

        if !text.contains("@all") {
            content.hasMentionedAll = false
        }

        // Mention normalization above is part of the same submitted draft and may trigger
        // `content.didSet`; capture the final revision that was handed to Core Data.
        draftPersistenceGate.updateSubmittedRevision(contentRevision)

        if let threadParentMessageId = content.threadMessage?.id {
            let messageController = channelController.client.messageController(
                cid: cid,
                messageId: threadParentMessageId
            )

            messageController.createNewReply(
                text: text,
                attachments: content.attachments,
                stickerUrl: content.stickerUrl,
                mentionedUserIds: content.mentionedUsers.map(\.userId),
                mentionedAll: content.hasMentionedAll,
                quotedMessageId: content.quotingMessage?.id,
                completion: { [weak self] result in
                    switch result {
                    case .success:
                        self?.completePendingDraftPersistence(succeeded: true)
                    case .failure:
                        self?.completePendingDraftPersistence(succeeded: false)
                    }
                }
            )
            return
        }

        channelController.createNewMessage(
            text: text,
            attachments: content.attachments,
            stickerUrl: content.stickerUrl,
            mentionedUserIds: content.mentionedUsers.map(\.userId),
            mentionedAll: content.hasMentionedAll,
            quotedMessageId: content.quotingMessage?.id,
            completion: { [weak self] result in
                switch result {
                case .success:
                    self?.completePendingDraftPersistence(succeeded: true)
                case .failure:
                    self?.completePendingDraftPersistence(succeeded: false)
                }
            }
        )
    }

    private func completePendingDraftPersistence(succeeded: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.completePendingDraftPersistence(succeeded: succeeded)
            }
            return
        }

        traceComposerSubmit(succeeded ? "draft_saved" : "draft_failed")
        let shouldClear = draftPersistenceGate.complete(
            succeeded: succeeded,
            currentRevision: contentRevision
        )
        defer { pendingDraftCooldownDuration = nil }

        if succeeded, let cooldownDuration = pendingDraftCooldownDuration {
            cooldownTracker.start(with: cooldownDuration)
        }

        guard shouldClear else { return }
        content.clear()
        mentionTokens = []
        channelController?.saveComposerUnsentContent(nil)
    }

    /// Updates an existing message.
    /// - Parameters:
    ///   - id: The id of the editing message.
    ///   - newText: The new text content of the message.
    open func editMessage(withId id: MessageId,
                          newText: String,
                          mentionedUserIds: [UserId] = [],
                          mentionedAll: Bool = false) {
        guard let cid = channelController?.cid else { return }
        let messageController = channelController?.client.messageController(
            cid: cid,
            messageId: id
        )
        // TODO: Adjust LLC to edit mentions
        messageController?.editMessage(
            text: newText,
            attachments: content.attachments,
            mentionedUserIds:mentionedUserIds,
            mentionedAll: mentionedAll
        )
    }

    /// Returns a potential user mention in case the user is currently typing a username.
    /// - Parameter textView: The text view of the message input view where the user is typing.
    /// - Returns: A tuple with the potential user mention and the position of the mention so it can be autocompleted.
    open func typingMention(in textView: UITextView) -> (String, NSRange)? {
        guard let typingSuggestion = mentionSuggester.typingSuggestion(in: textView) else {
            return nil
        }

        return (typingSuggestion.text, typingSuggestion.locationRange)
    }

    /// Returns a potential command in case the user is currently typing a command.
    /// - Parameter textView: The text view of the message input view where the user is typing.
    /// - Returns: A string of the corresponding potential command.
    open func typingCommand(in textView: UITextView) -> String? {
        let typingSuggestion = commandSuggester.typingSuggestion(in: textView)
        return typingSuggestion?.text
    }

    /// Shows the command suggestions for the potential command the current user is typing.
    /// - Parameter typingCommand: The potential command that the current user is typing.
    open func showCommandSuggestions(for typingCommand: String) {
        let availableCommands = channelController?.channel?.config?.commands ?? []

        // Don't show the commands suggestion VC if there are no commands
        guard availableCommands.isEmpty == false else { return }

        var commandHints: [Command] = availableCommands

        if !typingCommand.isEmpty {
            commandHints = availableCommands.filter {
                $0.name.range(of: typingCommand, options: .caseInsensitive) != nil
            }
        }

        let typingCommandMatches: ((Command) -> Bool) = { availableCommand in
            availableCommand.name.compare(typingCommand, options: .caseInsensitive) == .orderedSame
        }
        if let foundCommand = availableCommands.first(where: typingCommandMatches), !content.hasCommand {
            content.addCommand(foundCommand)

            dismissSuggestions()
            return
        }

        let dataSource = MessageComposerSuggestionsCommandDataSource(
            with: commandHints,
            collectionView: suggestionsVC.collectionView
        )
        suggestionsVC.dataSource = dataSource
        suggestionsVC.didSelectItemAt = { [weak self] commandIndex in
            guard let hintCommand = commandHints[safe: commandIndex] else {
                indexNotFoundAssertion()
                return
            }

            self?.content.addCommand(hintCommand)

            self?.dismissSuggestions()
        }

        showSuggestions()
    }

    /// Returns the query to be used for searching users across the whole app.
    ///
    /// This function is called in `showMentionSuggestions` to retrieve the query
    /// that will be used to search the users. You should override this if you want to change the
    /// user searching logic.
    ///
    /// - Parameter typingMention: The potential user mention the current user is typing.
    /// - Returns: `UserListQuery` instance that will be used for searching users.
    open func queryForMentionSuggestionsSearch(typingMention term: String) -> UserListQuery {
        UserListQuery(
            filter: .or([
                .autocomplete(.name, text: term),
                .autocomplete(.id, text: term)
            ]),
            sort: [.init(key: .name, isAscending: true)],
            projectId: channelController?.cid?.projectId
        )
    }

    /// Returns the query to be used for searching members inside a channel.
    ///
    /// This function is called in `showMentionSuggestions` to retrieve the query
    /// that will be used to search for members. You should override this if you want to change the
    /// member searching logic.
    ///
    /// - Parameter typingMention: The potential user mention the current user is typing.
    /// - Returns: `ChannelMemberListQuery` instance that will be used for searching members in a channel.
    open func queryForChannelMentionSuggestionsSearch(typingMention term: String) -> ChannelMemberListQuery? {
        guard let cid = channelController?.cid else {
            return nil
        }
        return ChannelMemberListQuery(
            cid: cid,
            filter: .autocomplete(.name, text: term),
            sort: [.init(key: .name, isAscending: true)]
        )
    }

    /// Returns the member list controller to be used for searching members inside a channel.
    ///
    /// - Parameter term: The potential user mention the current user is typing.
    /// - Returns: `ChannelMemberListController` instance that will be used for searching members in a channel.
    open func makeMemberListControllerForMemberSuggestions(typingMention term: String) -> ChannelMemberListController? {
        guard let query = queryForChannelMentionSuggestionsSearch(typingMention: term) else { return nil }
        return userSearchController.client.memberListController(query: query)
    }

    /// Shows the mention suggestions for the potential mention the current user is typing.
    /// - Parameters:
    ///   - typingMention: The potential user mention the current user is typing.
    ///   - mentionRange: The position where the current user is typing a mention to it can be replaced with the suggestion.
    open func showMentionSuggestions(for typingMention: String, mentionRange: NSRange) {
        guard !content.text.isEmpty else {
            // Because we do not have cancellation, when a mention request is finished it can happen
            // that we already published the message, so we don't need to show the suggestions anymore.
            return
        }
        guard let dataSource = makeMentionSuggestionsDataSource(for: typingMention) else {
            return
        }
        suggestionsVC.dataSource = dataSource
        suggestionsVC.didSelectItemAt = { [weak self] userIndex in
            guard let self = self else { return }

            var mentionObject: MentionSuggestionView.Content
            if dataSource.mentionedAll, userIndex == 0 {
                mentionObject = .allUser
            } else {
                guard let user = dataSource.mentionedAll ? dataSource.users[safe: userIndex - 1] : dataSource.users[safe: userIndex] else {
                    indexNotFoundAssertion()
                    return
                }
                mentionObject = .mention(user)
            }
            insertMentionObject(mentionObject, at: mentionRange, typingMention: typingMention)
        }

        showSuggestions()
    }

    /// Creates a `MessageComposerSuggestionsMentionDataSource` with data from local cache, user search or channel members.
    /// The source of the data will depend on `mentionAllAppUsers` flag and the amount of members in the channel.
    /// - Parameter typingMention: The potential user mention the current user is typing.
    /// - Returns: A `MessageComposerSuggestionsMentionDataSource` instance.
    public func makeMentionSuggestionsDataSource(for typingMention: String) -> MessageComposerSuggestionsMentionDataSource? {
        guard let channel = channelController?.channel else {
            return nil
        }

        guard let currentUserId = channelController?.client.currentUserId else {
            return nil
        }

        let trimmedTypingMention = typingMention.trimmingCharacters(in: .whitespacesAndNewlines)
        let mentionedUsersNames = content.mentionedUsers.map(\.name)
        let mentionedUsersIds = content.mentionedUsers.map(\.userId)
        let mentionIsAlreadyPresent = mentionedUsersNames.contains(trimmedTypingMention) || mentionedUsersIds.contains(trimmedTypingMention)
        let shouldShowEmptyMentions = typingMention.isEmpty || mentionIsAlreadyPresent

        // Because we re-create the MessageComposerSuggestionsMentionDataSource always from scratch
        // We lose the results of the previous search query, so we need to provide it manually.
        let initialUsers: (String, [ChatUser]) -> [ChatUser] = { previousQuery, previousResult in
            if typingMention.isEmpty {
                return []
            }
            if typingMention.hasPrefix(previousQuery) || previousQuery.hasPrefix(typingMention) {
                return previousResult
            }
            return []
        }

        if mentionAllAppUsers {
            var previousResult = userSearchController.users
            let previousQuery = (userSearchController?.query?.filter?.value as? String) ?? ""
            if shouldShowEmptyMentions {
                userSearchController.clearResults()
                previousResult = []
            } else {
                userSearchController.search(
                    query: queryForMentionSuggestionsSearch(typingMention: typingMention)
                )
            }
            return MessageComposerSuggestionsMentionDataSource(
                collectionView: suggestionsVC.collectionView,
                searchController: userSearchController,
                memberListController: nil,
                initialUsers: initialUsers(previousQuery, previousResult),
                isMentionedAll: typingMention.isEmpty
            )
        }

        let memberCount = channel.memberCount
        if memberCount > channel.lastActiveMembers.count {
            var previousResult = Array(memberListController?.members ?? [])
            let previousQuery = (memberListController?.query.filter?.value as? String) ?? ""
            memberListController = makeMemberListControllerForMemberSuggestions(typingMention: typingMention)
            if shouldShowEmptyMentions {
                memberListController = nil
                previousResult = []
            } else {
                memberListController?.synchronize()
            }
            return MessageComposerSuggestionsMentionDataSource(
                collectionView: suggestionsVC.collectionView,
                searchController: userSearchController,
                memberListController: memberListController,
                initialUsers: initialUsers(previousQuery, previousResult),
                isMentionedAll: typingMention.isEmpty
            )
        }

        let usersCache = searchUsers(
            channel.lastActiveMembers.filter({ $0.memberRole != .pending && !$0.isBannedFromChannel && $0.userId != currentUserId}),
            by: typingMention,
            excludingId: currentUserId
        )
        return MessageComposerSuggestionsMentionDataSource(
            collectionView: suggestionsVC.collectionView,
            searchController: userSearchController,
            memberListController: nil,
            initialUsers: usersCache,
            isMentionedAll: typingMention.isEmpty
        )
    }

    /// Shows the suggestions view
    open func showSuggestions() {
        if !suggestionsVC.isPresented, let parent = parent {
            parent.addChildViewController(suggestionsVC, targetView: parent.view)

            let suggestionsView = suggestionsVC.view!
            suggestionsView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                suggestionsView.leadingAnchor.pin(equalTo: parent.view.leadingAnchor),
                suggestionsView.trailingAnchor.pin(equalTo: parent.view.trailingAnchor),
                composerView.topAnchor.pin(equalToSystemSpacingBelow: suggestionsView.bottomAnchor),
                suggestionsView.topAnchor.pin(greaterThanOrEqualTo: parent.view.safeAreaLayoutGuide.topAnchor)
            ])
        }
    }

    /// Dismisses the suggestions view.
    open func dismissSuggestions() {
        suggestionsVC.removeFromParent()
        suggestionsVC.view.removeFromSuperview()
    }

    /// The links in the current input text have changed
    /// - Parameter links: The new parsed links from the input text.
    open func didChangeLinks(_ links: [TextLink]) {
        guard channelConfig?.urlEnrichmentEnabled == true else {
            return
        }

        // We only show the link preview if there no other types of attachments.
        guard content.hasOnlyLinkAttachments else {
            dismissLinkPreview()
            return
        }

        /// We only try to display the link preview of the first link.
        guard let link = links.first else {
            dismissLinkPreview()
            return
        }
    }

    /// Shows the link preview view.
    open func showLinkPreview(for linkPayload: LinkAttachmentPayload) {
        Animate {
            self.composerView.linkPreviewView.isHidden = false
            self.composerView.linkPreviewView.content = .init(linkAttachmentPayload: linkPayload)
        }
    }

    /// Dismisses the link preview view.
    open func dismissLinkPreview() {
        Animate {
            self.composerView.linkPreviewView.isHidden = true
            self.composerView.linkPreviewView.content = nil
        }
    }

    /// Creates and adds an attachment from the given URL to the `content`
    /// - Parameters:
    ///   - url: The URL of the attachment
    ///   - type: The type of the attachment
    open func addAttachmentToContent(
        from url: URL,
        type: AttachmentType
    ) throws {
        try addAttachmentToContent(from: url, type: type, info: [:])
    }

    /// Creates and adds an attachment from the given URL to the `content`
    /// - Parameters:
    ///   - url: The URL of the attachment
    ///   - type: The type of the attachment
    ///   - info: The metadata of the attachment
    open func addAttachmentToContent(
        from url: URL,
        type: AttachmentType,
        info: [LocalAttachmentInfoKey: Any]
    ) throws {
        guard let chatConfig = channelController?.client.config else {
            log.assertionFailure("Channel controller must be set at this point")
            return
        }

        if type != .linkPreview {
            let maxCount = max(1, chatConfig.maxAttachmentsPerMessage)
            guard ComposerAttachmentCountPolicy.canAccept(
                existingCount: userAttachmentCount,
                incomingCount: 1,
                maxAttachments: maxCount
            ) else {
                throw AttachmentValidationError.maxAttachmentCountExceeded(limit: maxCount)
            }
        }

        let fileSize = (info[.size] as? Int64)
            ?? (try? AttachmentFile(url: url, fileSize: nil).size)
        guard let fileSize, fileSize >= 0 else {
            throw ClientError.AttachmentURLNotFound()
        }

        let maxAttachmentSize = maxAttachmentSize(for: type)
        guard fileSize <= maxAttachmentSize else {
            throw AttachmentValidationError.maxFileSizeExceeded
        }

        var localMetadata = AnyAttachmentLocalMetadata()
        localMetadata.fileSize = Int(fileSize)

        if let assetId = info[.assetId] as? String {
            localMetadata.assetId = assetId
        }

        if let title = info[.name] as? String {
            localMetadata.title = title
        }

        if let width = info[.width] as? Int, let height = info[.height] as? Int {
            localMetadata.originalResolution = (
                width: Double(width),
                height: Double(height)
            )
        }

        if let image = info[.originalImage] as? UIImage {
            localMetadata.originalResolution = (
                width: Double(image.size.width),
                height: Double(image.size.height)
            )
        }

        if let thumbnailImage = info[.thumbnailImage] as? UIImage {
            let thumbnailData = thumbnailImage.jpegData(compressionQuality: 1)
            localMetadata.thumbnailData = thumbnailData
        }

        if let duration = info[.duration] as? TimeInterval {
            localMetadata.duration = duration
        }

        switch type {
        case .voiceRecording:
            localMetadata.duration = info[.duration] as? TimeInterval
            localMetadata.waveformData = info[.waveformData] as? [Float]
        default:
            /* No-op */
            break
        }

        let attachment = try AnyAttachmentPayload(
            localFileURL: url,
            attachmentType: type,
            localMetadata: localMetadata
        )
        content.attachments.append(attachment)
    }

    /// The maximum upload file size depending on the attachment type.
    ///
    /// Effective-E2EE channels use the plaintext limit dictated by the E2EE
    /// frame/ciphertext contract. Other channels use the configured SDK limit.
    /// - Parameter attachmentType: The attachment type that is being uploaded.
    /// - Returns: The applicable plaintext file-size limit in bytes.
    open func maxAttachmentSize(for attachmentType: AttachmentType) -> Int64 {
        guard let client = channelController?.client else {
            log.assertionFailure("Channel controller must be set at this point")
            return AttachmentValidationError.fileSizeMaxLimitFallback
        }
        let isE2ee = channelController?.isE2eeEnabled == true
        return ComposerAttachmentSizePolicy.maximumSize(
            standardLimit: client.config.maxAttachmentSize,
            e2eeLimit: client.config.maxE2eeAttachmentSize,
            isE2ee: isE2ee
        )
    }

    /// Shows an alert for the error thrown when adding attachment to a composer.
    /// - Parameters:
    ///   - attachmentURL: The attachment's file URL.
    ///   - attachmentType: The type of attachment.
    ///   - error: The thrown error.
    open func handleAddAttachmentError(
        attachmentURL: URL,
        attachmentType: AttachmentType,
        error: Error
    ) {
        switch error {
        case AttachmentValidationError.maxFileSizeExceeded:
            showAttachmentExceedsMaxSizeAlert(for: attachmentType)
        case AttachmentValidationError.maxAttachmentCountExceeded(let limit):
            showAttachmentExceedsMaxCountAlert(limit: limit)
        default:
            log.assertionFailure(error.localizedDescription)
        }
    }

    /// Resumes the cooldown if the channel has currently an active cooldown.
    public func resumeCurrentCooldown() {
        if let currentCooldownTime = channelController?.currentCooldownTime() {
            cooldownTracker.start(with: currentCooldownTime)
        }
    }

    public func resumeUnsentContent(_ unsentContent: ComposerContent) {
        let newContent = Content(with: unsentContent)
        setContent(newContent)
    }

    public func textContentDidChanged() {
        if self.inputContainsFilterKeyword {
            alertRouter.showInputTextContaintFilterWordAlert()
        } else if !self.canSendLinks, self.inputContainsLinks {
            alertRouter.showCanNotSendLinkAlert()
        }
    }

    public func updateUnsentContent() {
        if content.text.isEmpty || content.isVoiceRecording {
            channelController?.saveComposerUnsentContent(nil)
        } else {

            let unsentContent = ComposerContent(text: getMentionContent(from: content.text,
                                                                        tokens: mentionTokens),
                                                displayText: content.text,
                                                state: content.state.rawValue,
                                                hasMentionAll: content.hasMentionedAll,
                                                mentionUsers: content.mentionedUsers,
                                                quotingMessage: content.quotingMessage,
                                                threadMessage: content.threadMessage,
                                                editingMessage: content.editingMessage,
                                                createdAt: Date())
            channelController?.saveComposerUnsentContent(unsentContent)
        }
    }
    // MARK: - UITextViewDelegate

    open func textViewDidChange(_ textView: UITextView) {
        updateMenuButtonVisibility()
        guard textView.text != content.text else { return }
        shouldAutoUpdateTextViewContent = false
        content.text = textView.text
        shouldAutoUpdateTextViewContent = true
    }

    open func textView(
        _ textView: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        guard !content.mentionedUsers.isEmpty else {
            return true
        }

        // Check if changed range contain mention
        var removeTokenIndexs: [Int] = []
        var updatedRange: NSRange = range

        for (index, token) in mentionTokens.enumerated() {
            guard let mentionRange = Range(token.range, in: textView.text) else {
                continue
            }
            if NSIntersectionRange(range, token.range).length > 0 {
                removeTokenIndexs.append(index)
                updatedRange = updatedRange.merge(with: token.range)
            }
        }

        //
        guard !removeTokenIndexs.isEmpty else {
            let newText = (textView.text as NSString).replacingCharacters(in: range, with: text)
            updateAllMentionTokenRange(replaceTextRange: range , indexOffset: (newText as NSString).length - (textView.text as NSString).length)
            return true
        }

        let currentText = textView.text as? NSString ?? ""

        // Update caret location
        let newCaretLocation = updatedRange.location + (text as NSString).length

        // Remove overlap mention
        for removeTokenIndex in removeTokenIndexs.sorted(by: >) {
            mentionTokens.remove(at: removeTokenIndex)
        }
        let newText = currentText.replacingCharacters(in: updatedRange, with: text)
        updateAllMentionTokenRange(replaceTextRange: updatedRange, indexOffset: (newText as NSString).length - (currentText as NSString).length)
        textView.text = newText
        textView.selectedRange = NSRange(location: newCaretLocation, length: 0)
        return false
    }

    // MARK: - UIImagePickerControllerDelegate

    open func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        picker.dismiss(animated: true) { [weak self] in
            let urlAndType: (URL, AttachmentType)
            if let imageURL = info[.imageURL] as? URL {
                urlAndType = (imageURL, .image)
            } else if let videoURL = info[.mediaURL] as? URL {
                urlAndType = (videoURL, .video)
            } else if let editedImage = info[.editedImage] as? UIImage,
                      let editedImageURL = try? editedImage.temporaryLocalFileUrl() {
                urlAndType = (editedImageURL, .image)
            } else if let originalImage = info[.originalImage] as? UIImage,
                      let originalImageURL = try? originalImage.temporaryLocalFileUrl() {
                urlAndType = (originalImageURL, .image)
            } else {
                log.error("Unexpected item selected in image picker")
                return
            }

            var localAttachmentInfo: [LocalAttachmentInfoKey: Any] = [:]
            if let originalImage = info[.originalImage] {
                localAttachmentInfo[.originalImage] = originalImage
            }

            do {
                try self?.addAttachmentToContent(
                    from: urlAndType.0,
                    type: urlAndType.1,
                    info: localAttachmentInfo
                )
            } catch {
                self?.handleAddAttachmentError(
                    attachmentURL: urlAndType.0,
                    attachmentType: urlAndType.1,
                    error: error
                )
            }
        }
    }

    open func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard !results.isEmpty else {
            _Concurrency.Task {
                await dismissPhotoPicker(picker)
            }
            return
        }
        let maxCount = maxAttachmentsPerMessage
        guard ComposerAttachmentCountPolicy.canAccept(
            existingCount: userAttachmentCount,
            incomingCount: results.count,
            maxAttachments: maxCount
        ) else {
            _Concurrency.Task {
                await dismissPhotoPicker(picker)
                await MainActor.run {
                    self.showAttachmentExceedsMaxCountAlert(limit: maxCount)
                }
            }
            return
        }
        _Concurrency.Task {
            do {
                let limitedAssetIds = await limitedAssets(results)
                if !limitedAssetIds.isEmpty {
                    let aproveIds = await PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: picker)
                    if !Set(limitedAssetIds).isSuperset(of: aproveIds) {
                        throw ClientError.Unexpected("Don't have permission to pick limited assets")
                    }
                }

                // Return to the chat before PhotoKit metadata/thumbnail work. Large or iCloud-backed
                // videos must never leave PHPicker covering the pending-message UI while processing.
                await dismissPhotoPicker(picker)
                let attachmentResults = try await self.handlePickerResults(results)

                await MainActor.run {
                    let currentLimit = self.maxAttachmentsPerMessage
                    guard ComposerAttachmentCountPolicy.canAccept(
                        existingCount: self.userAttachmentCount,
                        incomingCount: attachmentResults.count,
                        maxAttachments: currentLimit
                    ) else {
                        self.showAttachmentExceedsMaxCountAlert(limit: currentLimit)
                        return
                    }
                    let attachmentPickerResults = attachmentResults
                        .sorted { $0.0 < $1.0 }
                        .map(\.1)
                    for result in attachmentPickerResults {
                        do {
                            try self.addAttachmentToContent(
                                from: result.url,
                                type: result.attachmentType,
                                info: result.attachmentInfo
                            )
                        } catch {
                            self.handleAddAttachmentError(
                                attachmentURL: result.url,
                                attachmentType: result.attachmentType,
                                error: error
                            )
                            break
                        }
                    }
                }
            } catch(let error) {
                await dismissPhotoPicker(picker)
                await MainActor.run {
                    self.presentAlert(title: "Error", message: "Failed to load attachment")
                }
                log.error(error)
            }
        }
    }

    func handlePickerResults(_ results: [PHPickerResult]) async throws -> [(Int, AttachmentPickerResult)] {
        try await withThrowingTaskGroup(of: (Int, AttachmentPickerResult).self, body: { group in
            for (index, result) in results.enumerated() {
                group.addTask { [weak self] in
                    guard let self else {
                        throw(ClientError.Unexpected("Self has been deallocated"))
                    }
                    let attachment = try await self.handlePickerResult(result)
                    return (index, attachment)
                }
            }
            var attachments: [(Int, AttachmentPickerResult)] = []
            for try await attachment in group {
                attachments.append(attachment)
            }

            return attachments
        })
    }

    func handlePickerResult(_ result:PHPickerResult) async throws -> AttachmentPickerResult {
        let prov = result.itemProvider
        // Load attachment's info
        var localAttachmentInfo = try await getAttachmentInfos(of: result)

        if prov.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            let fileName = localAttachmentInfo[.name] as? String
                ?? fileName(of: prov, result: result, type: UTType.movie)
            return .init(
                url: ComposerPhotoPickerVideoSource.placeholderURL(fileName: fileName),
                attachmentType: .video,
                attachmentInfo: localAttachmentInfo
            )
        } else if prov.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let item = try await prov.loadItem(forTypeIdentifier: UTType.image.identifier)
            if let url = item as? URL {
                return .init(url: url, attachmentType: .image, attachmentInfo: localAttachmentInfo)
            } else if let data = item as? Data {
                let fileName = localAttachmentInfo[.name] as? String ?? fileName(of: prov, result: result, type: UTType.image)
                let tempURL = try data.copyToTemporaryLocalFileUrl(fileName)
                return .init(url: tempURL, attachmentType: .image, attachmentInfo: localAttachmentInfo)
            } else if let image = item as? UIImage {
                let tempURL = try image.temporaryLocalFileUrl(fileName: fileName(of: prov, result: result, type: UTType.image))
                localAttachmentInfo[.originalImage] = image
                return .init(url: tempURL, attachmentType: .image, attachmentInfo: localAttachmentInfo)
            } else {
                throw(ClientError("PHPickerResult return unexpected type: \(String(describing: type(of: item)))"))
            }
        } else {
            throw(ClientError("PHPicker result does not have a valid UTType"))
        }
    }

    private func getAttachmentInfos(of result: PHPickerResult) async throws -> [LocalAttachmentInfoKey: Any] {
        var localAttachmentInfo: [LocalAttachmentInfoKey: Any] = [:]
        
        guard let assetId = result.assetIdentifier else {
            throw ClientError.Unexpected("Can't asset with id: \(result.assetIdentifier ?? "nil")")
        }
        localAttachmentInfo[.assetId] = assetId
        let metadata = try await ComposerPhotoLibraryLookup.metadata(assetId: assetId)
        localAttachmentInfo[.duration] = metadata.duration
        localAttachmentInfo[.width] = metadata.width
        localAttachmentInfo[.height] = metadata.height
        localAttachmentInfo[.size] = metadata.fileSize
        localAttachmentInfo[.name] = metadata.fileName
        if let thumbnailImage = await getThumbnailImage(forAssetId: assetId) {
            localAttachmentInfo[.thumbnailImage] = thumbnailImage
        }
        return localAttachmentInfo
    }

    private func fileName(of provider: NSItemProvider, result: PHPickerResult, type: UTType) -> String {
        // Photos metadata is loaded off-main before this fallback is needed. Do not perform a
        // second synchronous PHAsset lookup from the picker/UI path.
        var defaultFileExt: String = ""
        switch type {
        case .movie, .video: defaultFileExt = "mov"
        case .image: defaultFileExt = "jpg"
        default: defaultFileExt = "jpg"
        }
        let suggested = provider.suggestedName ?? UUID().uuidString
        let ext = type.preferredFilenameExtension ?? defaultFileExt
        if suggested.contains(".") {
            return suggested
        } else {
            return "\(suggested).\(ext)"
        }
    }

    private func getThumbnailImage(forAssetId assetId: String) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let gate = ComposerThumbnailContinuation(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
                guard let asset = assets.firstObject else {
                    gate.resolve(nil)
                    return
                }
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.isSynchronous = false
                options.isNetworkAccessAllowed = true

                let manager = PHImageManager.default()
                let requestId = manager.requestImage(
                    for: asset,
                    targetSize: .init(width: 300, height: 300),
                    contentMode: .aspectFit,
                    options: options
                ) { image, info in
                    if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                    gate.resolve(image)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                    manager.cancelImageRequest(requestId)
                    gate.resolve(nil)
                }
            }
        }
    }

    private func limitedAssets(_ results: [PHPickerResult]) async -> [String] {
        await ComposerPhotoLibraryLookup.unavailableAssetIds(results.compactMap(\.assetIdentifier))
    }

    private func dismissPhotoPicker(_ picker: PHPickerViewController) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard picker.presentingViewController != nil else {
                    continuation.resume()
                    return
                }
                picker.dismiss(animated: true) {
                    continuation.resume()
                }
            }
        }
    }
    // MARK: - UIDocumentPickerViewControllerDelegate

    open func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !urls.isEmpty else { return }
        let maxCount = maxAttachmentsPerMessage
        guard ComposerAttachmentCountPolicy.canAccept(
            existingCount: userAttachmentCount,
            incomingCount: urls.count,
            maxAttachments: maxCount
        ) else {
            let showLimitAlert: () -> Void = { [weak self] in
                self?.showAttachmentExceedsMaxCountAlert(limit: maxCount)
            }
            if controller.presentingViewController != nil {
                controller.dismiss(animated: true, completion: showLimitAlert)
            } else {
                DispatchQueue.main.async(execute: showLimitAlert)
            }
            return
        }
        let videoCandidates = urls.filter(ComposerDocumentVideoRouting.isVideoCandidate)
        guard !videoCandidates.isEmpty else {
            addDocumentAttachments(urls, videoURLs: [])
            return
        }

        let presentChoice: () -> Void = { [weak self] in
            guard let self else { return }
            self.presentDocumentVideoChoice(urls: urls, videoCandidates: videoCandidates)
        }
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true, completion: presentChoice)
        } else {
            DispatchQueue.main.async(execute: presentChoice)
        }
    }

    private func presentDocumentVideoChoice(urls: [URL], videoCandidates: [URL]) {
        let sendAsFile = UIAlertAction(
            title: L10n.Composer.Picker.sendAsFile,
            style: .default
        ) { [weak self] _ in
            self?.addDocumentAttachments(urls, videoURLs: [])
        }
        let sendAsVideo = UIAlertAction(
            title: L10n.Composer.Picker.sendAsVideo,
            style: .default
        ) { [weak self] _ in
            self?.validateAndAddVideoDocuments(urls, videoCandidates: videoCandidates)
        }
        let cancel = UIAlertAction(title: L10n.Alert.Actions.cancel, style: .cancel)
        presentAlert(
            title: L10n.Composer.Picker.documentVideoTitle,
            message: L10n.Composer.Picker.documentVideoMessage,
            preferredStyle: .actionSheet,
            actions: [sendAsFile, sendAsVideo, cancel],
            sourceView: composerView.composerMenuButton
        )
    }

    private func validateAndAddVideoDocuments(_ urls: [URL], videoCandidates: [URL]) {
        _Concurrency.Task { [weak self] in
            var playable = true
            for url in videoCandidates where playable {
                playable = await ComposerDocumentVideoRouting.isNativelyPlayable(url)
            }
            await MainActor.run {
                guard let self else { return }
                if playable {
                    self.addDocumentAttachments(urls, videoURLs: Set(videoCandidates))
                } else {
                    let sendAsFile = UIAlertAction(
                        title: L10n.Composer.Picker.sendAsFile,
                        style: .default
                    ) { [weak self] _ in
                        self?.addDocumentAttachments(urls, videoURLs: [])
                    }
                    self.presentAlert(
                        title: L10n.Composer.Picker.videoUnsupportedTitle,
                        message: L10n.Composer.Picker.videoUnsupportedMessage,
                        actions: [
                            sendAsFile,
                            UIAlertAction(title: L10n.Alert.Actions.cancel, style: .cancel)
                        ]
                    )
                }
            }
        }
    }

    private func addDocumentAttachments(_ urls: [URL], videoURLs: Set<URL>) {
        let maxCount = maxAttachmentsPerMessage
        guard ComposerAttachmentCountPolicy.canAccept(
            existingCount: userAttachmentCount,
            incomingCount: urls.count,
            maxAttachments: maxCount
        ) else {
            showAttachmentExceedsMaxCountAlert(limit: maxCount)
            return
        }
        for fileURL in urls {
            let attachmentType: AttachmentType = videoURLs.contains(fileURL) ? .video : .file
            do {
                try addAttachmentToContent(from: fileURL, type: attachmentType, info: [:])
            } catch {
                handleAddAttachmentError(
                    attachmentURL: fileURL,
                    attachmentType: attachmentType,
                    error: error
                )
                break
            }
        }
    }

    /// Shows an alert saying that attachment's size exceeds the limit.
    open func showAttachmentExceedsMaxSizeAlert() {
        showAttachmentExceedsMaxSizeAlert(for: .file)
    }

    /// Shows an alert with the effective limit for the attachment type.
    open func showAttachmentExceedsMaxSizeAlert(for attachmentType: AttachmentType) {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB]
        formatter.countStyle = .binary
        formatter.includesUnit = true
        formatter.isAdaptive = false
        let formattedLimit = formatter.string(
            fromByteCount: maxAttachmentSize(for: attachmentType)
        )
        presentAlert(message: L10n.Attachment.maxSizeExceededFormat(formattedLimit))
    }

    /// Shows an alert saying that the attachment count exceeds the per-message limit.
    open func showAttachmentExceedsMaxCountAlert(limit: Int? = nil) {
        let effectiveLimit = max(1, limit ?? maxAttachmentsPerMessage)
        presentAlert(message: L10n.Attachment.maxCountExceededFormat(effectiveLimit))
    }

    /// Shows an alert saying that the message text exceeds the maximum character limit.
    open func showMessageExceedsMaxLengthAlert(limit: Int? = nil) {
        let effectiveLimit = max(1, limit ?? maxMessageLength)
        presentAlert(message: L10n.Composer.maxLengthExceededFormat(effectiveLimit))
    }

    // MARK: - InputTextViewClipboardAttachmentDelegate

    open func inputTextView(_ inputTextView: InputTextView, didPasteImage image: UIImage) {
        guard let imageUrl = try? image.temporaryLocalFileUrl() else {
            log.error("Could not create temporary local file from image")
            return
        }

        let type: AttachmentType = .image
        do {
            try addAttachmentToContent(
                from: imageUrl,
                type: type,
                info: [.originalImage: image]
            )
        } catch {
            handleAddAttachmentError(
                attachmentURL: imageUrl,
                attachmentType: type,
                error: error
            )
        }
    }

    // MARK: - VoiceRecordingDelegate

    public func voiceRecording(
        _ voiceRecordingVC: VoiceRecordingViewController,
        addAttachmentFromLocation location: URL,
        duration: TimeInterval,
        waveformData: [Float]
    ) {
        do {
            try addAttachmentToContent(
                from: location,
                type: .voiceRecording,
                info: [
                    .duration: duration,
                    .waveformData: waveformData
                ]
            )
        } catch {
            handleAddAttachmentError(
                attachmentURL: location,
                attachmentType: .voiceRecording,
                error: error
            )
        }
    }

    public func voiceRecordingPublishMessage(_ voiceRecordingVC: VoiceRecordingViewController) {
        publishMessage()
    }

    public func voiceRecordingWillBeginRecording(_ voiceRecordingVC: VoiceRecordingViewController) {
        /* No-op */
    }

    public func voiceRecordingDidBeginRecording(_ voiceRecordingVC: VoiceRecordingViewController) {
        content.recording()
    }

    public func voiceRecordingDidLockRecording(_ voiceRecordingVC: VoiceRecordingViewController) {
        content.recordingLocked()
    }

    public func voiceRecordingDidStopRecording(_ voiceRecordingVC: VoiceRecordingViewController) {
        content = .init(
            text: content.text,
            state: .new,
            editingMessage: content.editingMessage,
            quotingMessage: content.quotingMessage,
            threadMessage: content.threadMessage,
            attachments: content.attachments,
            stickerUrl: content.stickerUrl,
            mentionedUsers: content.mentionedUsers,
            mentionedAll: content.hasMentionedAll,
            command: content.command
        )
    }

    public func voiceRecording(
        _ voiceRecordingVC: VoiceRecordingViewController,
        presentFloatingView floatingView: UIView
    ) {
        if let parent = parent {
            floatingView.translatesAutoresizingMaskIntoConstraints = false
            parent.view.addSubview(floatingView)
            NSLayoutConstraint.activate([
                floatingView.leadingAnchor.pin(equalTo: parent.view.leadingAnchor),
                floatingView.trailingAnchor.pin(equalTo: parent.view.trailingAnchor),
                composerView.topAnchor.pin(equalTo: floatingView.bottomAnchor),
                floatingView.topAnchor.pin(greaterThanOrEqualTo: parent.view.safeAreaLayoutGuide.topAnchor)
            ])
        }
    }

    // MARK: - StickerListViewControllerDelegate
    public func stickerListViewController(_ viewController: StickerListViewController, didSelectStickerURL url: URL) {
        textView.resignFirstResponder()
        textView.inputView = nil
        content.text = ""
        content.attachments = []
        content.stickerUrl = url
        publishMessage()
    }
    // MARK: - ComposerBlockedViewDelegate
    public func composerBlockedViewDidSelectUnblockUser(in view: ComposerBlockedView) {
        view.unBlockedButton.isEnabled = false
        channelController?.toggleBlockedChannelState(completion: { [weak self] result in
            switch result {
            case .success:
                DispatchQueue.main.async {
                    self?.updateComposerDisableView()
                }
            case .failure:
                DispatchQueue.main.async {
                    self?.presentAlert(title: "Unable to unblock the user. Please try again.")
                }
            }
            view.unBlockedButton.isEnabled = true
        })
    }
    // MARK: - ComposerGuestViewDelegate
    public func composerGuestViewDidSelectJoinChannel(in view: ComposerGuestView) {
        view.joinChannelButton.isEnabled = false
        channelController?.joinPublicChannel(completion: { [weak self] error in
            if let error = error {
                DispatchQueue.main.async {
                    self?.presentAlert(title: "Unable to join this channel. Please try again.")
                }
            } else {
                self?.updateComposerDisableView()
            }
            view.joinChannelButton.isEnabled = true
        })
    }

    // MARK: - Gesture reconizer delegate
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // Alow to pass tap event to text view.
        return true
    }
    // MARK: - Private

    private func presentAlert(
        title: String? = nil,
        message: String? = nil,
        preferredStyle: UIAlertController.Style = .alert,
        actions: [UIAlertAction] = [
            .init(title: L10n.Alert.Actions.ok, style: .default, handler: { _ in })
        ],
        sourceView: UIView? = nil
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: preferredStyle)
        alert.popoverPresentationController?.sourceView = sourceView
        actions.forEach(alert.addAction)

        present(alert, animated: true)
    }

    func insertMentionObject(_ mentionObject: MentionSuggestionView.Content,
                             at mentionRange: NSRange,
                             typingMention: String) {
        let textView = self.composerView.inputMessageView.textView
        let text = textView.text as NSString
        let mentionString = mentionObject.mentionString + " "
        let mentionDisplayString = mentionObject.mentionsDisplayString + " "
        let currentText = textView.text ?? ""

        guard mentionRange.length <= mentionDisplayString.count else {
            return self.dismissSuggestions()
        }

        let messageTextRange = NSRange(location: mentionRange.location - 1,
                               length: mentionRange.length + 1)

        let newText = text.replacingCharacters(in: messageTextRange, with: mentionDisplayString)
        shouldAutoUpdateTextViewContent = false
        self.content.text = newText
        textView.text = newText
        // Update current mention index if needed
        updateAllMentionTokenRange(replaceTextRange: messageTextRange, indexOffset: newText.length - currentText.length)
        // Add mention user.
        switch mentionObject {
        case .allUser:
            self.content.hasMentionedAll = true
        case .mention(let chatUser):
            self.content.mentionedUsers.insert(chatUser)
            // Recalculate mention token
            let newToken = MentionToken(mentionString: mentionObject.mentionString,
                                        mentionDisplayString: mentionObject.mentionsDisplayString,
                                        range: NSRange(location: messageTextRange.location,
                                                       length: (mentionObject.mentionsDisplayString as NSString).length))
            if let firstIndex = mentionTokens.firstIndex(where: { $0.range.location > newToken.range.location }) {
                mentionTokens.insert(newToken, at: firstIndex)
            } else {
                mentionTokens.append(newToken)
            }
        }

        let caretLocation = messageTextRange.location + mentionDisplayString.count
        textView.selectedRange = NSRange(location: caretLocation, length: 0)
        shouldAutoUpdateTextViewContent = true
        self.dismissSuggestions()
    }

    /// searchUsers does an autocomplete search on a list of ChatUser and returns users with `id` or `name` containing the search string
    /// results are returned sorted by their edit distance from the searched string
    /// distance is calculated using the levenshtein algorithm
    /// both search and name strings are normalized (lowercased and by replacing diacritics)
    func searchUsers(_ users: [ChatUser], by searchInput: String, excludingId: String? = nil) -> [ChatUser] {
        let normalize: (String) -> String = {
            $0.lowercased().folding(options: .diacriticInsensitive, locale: .current)
        }
    
        let searchInput = normalize(searchInput)
    
        let matchingUsers = users.filter { $0.id != excludingId }
            .filter { searchInput.isEmpty || $0.id.contains(searchInput) || (normalize($0.name ?? "").contains(searchInput)) }
    
        let distance: (ChatUser) -> Int = {
            min($0.id.levenshtein(searchInput), $0.name?.levenshtein(searchInput) ?? 1000)
        }
    
        return Array(Set(matchingUsers)).sorted {
            /// a tie breaker is needed here to avoid results from flickering
            let dist = distance($0) - distance($1)
            if dist == 0 {
                return $0.id < $1.id
            }
            return dist < 0
        }
    }
}
// MARK: - ChannelControllerDelegate
extension ComposerViewController: ChannelControllerDelegate {
    public func channelController(
        _ channelController: ChannelController,
        didUpdateMessages changes: [ListChange<ChatMessage>]
    ) {
        cooldownTracker.start(with: channelController.currentCooldownTime())
    }

    public func channelController(_ channelController: ChannelController, didUpdateChannel channel: EntityChange<Channel>) {
        updateComposerDisableView()
        updateContentIfNeeded()
    }

    public func channelController(_ channelController: ChannelController, didReceiveMemberEvent: any MemberEvent) {
        updateComposerDisableView()
        updateContentIfNeeded()
    }
}
// MARK: - Helper for mention users
extension ComposerViewController {
    /// Recalculate token range values
    func updateAllMentionTokenRange(replaceTextRange: NSRange, indexOffset: Int) {
        let updatedTokens = mentionTokens.map { token in
            if token.range.location >= replaceTextRange.location {
                return MentionToken(mentionString: token.mentionString,
                                    mentionDisplayString: token.mentionDisplayString,
                                    range: NSRange(location: token.range.location + indexOffset,
                                                   length: token.range.length)
                                    )

            } else {
                return token
            }
        }
        self.mentionTokens = updatedTokens
    }

    /// Get display text from content text
    /// This will parse all mention string  to mention display string and update mentiontokens with new content
    /// Ex: @123 -> @Ermis....
    /// - Parameters:
    ///   - content:Current content text.
    ///  - Returns: The string that parse all mention text to mention display text.
    func getDisplayMentionContent(from content: Content) -> (String, [MentionToken]) {
        let mentionTokens: [MentionToken] = content.mentionedUsers.reduce(into: []) { partialResult, mentionUser in
            let ranges = content.text.ranges(of: mentionUser.mentionString)
                .map({ range in
                    let nsRange = NSRange(range, in: content.text)
                    return MentionToken(mentionString: mentionUser.mentionString,
                                        mentionDisplayString: mentionUser.mentionsDisplayString,
                                        range: nsRange)
                })
            partialResult.append(contentsOf: ranges)
        }.sorted(by: { $0.range.location < $1.range.location})

        var mentionDisplayRangeLocations: [Int] = []

        var lastMentionRangeLocation = 0

        var displayMentionContent: String = ""
        let contentTextLength = content.text.length
        for mentionToken in mentionTokens {
            let mentionRange = mentionToken.range
            // Copy text befor mention.
            let beforeRange = NSRange(location: lastMentionRangeLocation,
                                      length: mentionRange.location - lastMentionRangeLocation)
            let beforeString = content.text.subString(from: beforeRange)
            displayMentionContent.append(beforeString)
            // Add mention display range location
            mentionDisplayRangeLocations.append(displayMentionContent.length)
            // Add mention display text.
            displayMentionContent.append(mentionToken.mentionDisplayString)
            lastMentionRangeLocation = mentionToken.range.upperBound
        }
        // If have text after lastmention, add it.
        if lastMentionRangeLocation < contentTextLength {
            let lastRange = NSRange(location: lastMentionRangeLocation,
                                    length: contentTextLength - lastMentionRangeLocation)
            let afterString = content.text.subString(from: lastRange)
            displayMentionContent.append(afterString)
        }


        let mentionDisplayTokens = zip(mentionDisplayRangeLocations, mentionTokens)
            .map { mentionDisplayRangeLocation, mentionToken in
                let mentionDisplayRange = NSRange(location: mentionDisplayRangeLocation,
                                                  length: (mentionToken.mentionDisplayString as NSString).length)
                return MentionToken(mentionString: mentionToken.mentionString,
                                    mentionDisplayString: mentionToken.mentionDisplayString,
                                    range: mentionDisplayRange)
            }
        return (displayMentionContent, mentionDisplayTokens)
    }

    /// Get content from display text and mention token
    /// This will parse all mention diplay text to mention string
    /// Ex: @Ermis -> @123....
    /// - Parameters:
    ///   - displayText:Current display text.
    ///   - tokens: Array of mention token inside the given display text.
    ///  - Returns: The string that parse all mention display text to mention text.
    func getMentionContent(from displayText: String, tokens: [MentionToken]) -> String {
        var mentionText = displayText

        // Replace mention display string with mention string
        for token in tokens.reversed() {
            guard let range = Range(token.range, in: displayText) else {
                continue
            }
            mentionText = mentionText.replacingCharacters(in: range, with: token.mentionString)
        }
        return mentionText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A struct that holds information about a mentioned user within the text view's text.
    struct MentionToken {
        let mentionString: String
        var mentionDisplayString: String
        var range: NSRange
    }
}

extension ComposerViewController {
    struct AttachmentPickerResult {
        let url: URL
        let attachmentType: AttachmentType
        let attachmentInfo: [LocalAttachmentInfoKey: Any]
    }
}
