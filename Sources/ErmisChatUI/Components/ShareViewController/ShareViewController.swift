//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ImageIO
import UIKit
import Social
import ErmisChat
import UniformTypeIdentifiers


open class ShareViewController: _ViewController, UIProvider, ChannelListControllerDelegate, ChannelControllerDelegate, UITableViewDelegate, UITableViewDataSource {

    open private(set) lazy var loadingIndicator: UIActivityIndicatorView = {
        return UIActivityIndicatorView(style: .large).withoutAutoresizingMaskConstraints

    }()

    /// The `UITableView` instance that displays channel list.
    open private(set) lazy var tableView = createTableView()

    /// The `AlertsRouter` instance responsible for presenting alerts.
    open lazy var alertsRouter = components
        .alertsRouter
        .init(rootViewController: self)

    /// The data of the channel list.
    public private(set) var channels: [Channel] = [] {
        didSet {
            generateDisplayChannelList()
            tableView.reloadData()
            updateContentIfNeeded()
        }
    }

    public private(set) var displayChannels: [Channel] = []

    public private(set) var searchText: String?

    public var content = Content()
    public var messageId: MessageId?


    public var channelController: ChannelController?

    public var debouncer = Debouncer(0.3, queue: .main)

    /// The `ChannelListController` instance that provides channels data.
    public var controller: ChannelListController?
    public var messageController: MessageController?

    /// Directory inside the shared App Group container where incoming shared files are staged
    /// so the host app can read, preview, encrypt, upload, and resend them cross-process.
    public var sharedStagingDirectoryURL: URL?

    /// URL scheme used to wake the host app after staging a pending message in passive mode.
    public var openHostAppScheme: String? = "ermis"

    private let searchController = UISearchController()

    private var hasStartedLoadingItems: Bool = false

    private var hasFinishedLoadingItems: Bool = false

    private var failedItemCount: Int = 0

    private var pendingSendCid: ChannelId?

    private var isSendingMessage: Bool = false

    private var maximumContentSize: Int64 = 2_147_287_040

    /// The `OperationQueue` which handling incoming requests
    private let operationQueue: OperationQueue = {
        let operationQueue = OperationQueue(maxConcurrentCount: 3)
        operationQueue.name = "network.ermis.load-shared-content"
        operationQueue.qualityOfService = .userInitiated
        return operationQueue
    }()

    // MARK: - Setup
    open override func setUp() {
        title = L10n.Share.sendTo
        controller?.delegate = self
        navigationItem.searchController = searchController
        searchController.delegate = self
        searchController.searchResultsUpdater = self
        navigationItem.hidesSearchBarWhenScrolling = false
        if sharedStagingDirectoryURL != nil {
            getShareContentIfNeeded()
        }
    }

    open override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        getShareContentIfNeeded()
    }

    open override func setUpUI() {
        view.embed(tableView)
    }

    open override func setUpTheme() {
        view.backgroundColor = theme.colors.surface
        tableView.backgroundColor = theme.colors.surface
    }

    open override func contentDidChanged() {

    }
    
    public func initialize(with client: ErmisClient) {
        guard let currentUserId = client.currentUserId else {
            rejectShareRequest()
            return
        }

        if sharedStagingDirectoryURL == nil {
            sharedStagingDirectoryURL = client.config.sharedAttachmentsFolderURL
        }
        getShareContentIfNeeded()

        maximumContentSize = client.config.maxAttachmentSize
        let channelListQuery: ChannelListQuery = .init(
            filter: .joinedChannels(memberId: currentUserId,
                                    projectId: client.projectId ?? ""),
            sort: [
                .init(key: .default),
            ]
        )
        controller = client.channelListController(query: channelListQuery)
        controller?.delegate = self
        controller?.synchronize()
        reloadChannels()
    }

    open func isContentValid() -> Bool {
        var totalSize = Int64(content.text.utf8.count)
        for attachment in content.attachments {
            let attachmentSize = Int64(attachment.fileSize ?? 0)
            guard attachmentSize >= 0,
                  totalSize <= maximumContentSize - attachmentSize else {
                return false
            }
            totalSize += attachmentSize
        }
        return totalSize <= maximumContentSize
    }

    open func checkContentValid() {
        guard isContentValid() else {
            DispatchQueue.main.async { [weak self] in
                self?.presentShareErrorAlert(
                    message: "Tệp chia sẻ vượt quá dung lượng cho phép.",
                    cancelOnDismiss: true
                )
            }
            return
        }
    }

    private func getShareContentIfNeeded() {
        guard !hasStartedLoadingItems else { return }
        guard let inputItems = extensionContext?.inputItems, !inputItems.isEmpty else { return }
        hasStartedLoadingItems = true
        getShareContent()
    }

    func getShareContent() {
        var allOperations: [Foundation.Operation] = []
        let stagingDirectory = sharedStagingDirectoryURL

        for inputItem in extensionContext?.inputItems ?? [] {
            guard let extensionItem = inputItem as? NSExtensionItem else {
                continue
            }

            let operations = (extensionItem.attachments ?? []).map { provider in
                return AttachmentLoadOperation(
                    provider: provider,
                    stagingDirectory: stagingDirectory
                ) { [weak self] result in
                    DispatchQueue.main.async {
                        guard let self else {
                            return
                        }
                        switch result {
                        case .success(let loaded):
                            if let text = loaded.0, !text.isEmpty {
                                if !self.content.text.isEmpty {
                                    self.content.text.append("\n")
                                }
                                self.content.text.append(text)
                            }
                            if let attachment = loaded.1 {
                                self.content.attachments.append(attachment)
                            }
                        case .failure:
                            self.failedItemCount += 1
                        }
                    }
                }
            }
            allOperations.append(contentsOf: operations)
        }

        if allOperations.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.hasFinishedLoadingItems = true
                if let pendingCid = self?.pendingSendCid {
                    self?.pendingSendCid = nil
                    self?.performSend(to: pendingCid)
                }
            }
            return
        }

        let completionOperation = BlockOperation { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.hasFinishedLoadingItems = true
                self.checkContentValid()
                if let pendingCid = self.pendingSendCid {
                    self.pendingSendCid = nil
                    self.performSend(to: pendingCid)
                }
            }
        }

        for operation in allOperations {
            completionOperation.addDependency(operation)
        }

        operationQueue.addOperations(allOperations, waitUntilFinished: false)
        operationQueue.addOperation(completionOperation)
    }
    // MARK: - Action
    /// Updates the list view with the most updated channels.
    open func reloadChannels(completion: (() -> Void)? = nil) {
        channels = Array(controller?.channels ?? [])
        tableView.reloadData()
    }
    // MARK: - ChannelListControllerDelegate

    open func controllerWillChangeChannels(_ controller: ChannelListController) {
        tableView.layoutIfNeeded()
    }

    open func controller(
        _ controller: ChannelListController,
        didChangeChannels changes: [ListChange<Channel>]
    ) {
        reloadChannels()
    }

    public func controller(_ controller: DataController, didChangeState state: DataController.State) {
        switch state {
        case .localDataFetched:
            reloadChannels()
        case .remoteDataFetched:
            reloadChannels()
        default:
            break
        }
    }
    // MARK: - ChannelControllerDelegate
    public func channelController(_ channelController: ChannelController, didUpdateMessages changes: [ListChange<ChatMessage>]) {
        for change in changes {
            if case .update(let item, _) = change, messageId == item.id {
                if item.localState == nil {
                    DispatchQueue.main.async {
                        self.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
                    }
                    return
                } else if item.localState == .sendingFailed {
                    DispatchQueue.main.async { [weak self] in
                        self?.isSendingMessage = false
                        self?.tableView.reloadData()
                        self?.presentShareErrorAlert(message: "Không thể gửi tệp. Vui lòng thử lại trong ứng dụng.")
                    }
                    return
                }
            }
        }
    }

    // MARK: - TableView
    open func numberOfSections(in tableView: UITableView) -> Int {
        return displayChannels.count
    }

    open func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        let channel = displayChannels[section]
        if channel.topicsEnabled {
            return channel.topics?.count ?? 1
        }

        return 1
    }

    open func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(with: components.shareTableViewCell.self, for: indexPath)
        cell.itemView.delegate = self
        if let channel = channel(at: indexPath) {
            let avatarContent = ChannelAvatarView.Content(from: channel)
            let channelName = formatters.channelName.format(channel: channel,
                                                            forCurrentUserId: controller?.client.currentUserId)
            cell.itemView.content = channel
            cell.itemView.sendButton.isEnabled = !isSendingMessage
        }

        return cell
    }

    // MARK: - Helper
    func generateDisplayChannelList() {
        guard let searchText = searchText, !searchText.isEmpty else {
            displayChannels = channels
            return
        }
        let predicate = NSPredicate(format: "SELF CONTAINS[cd] %@", searchText)
        displayChannels = channels.filter {
            predicate.evaluate(with: $0.name)
        }
    }

    public func rejectShareRequest(with error: Error? = nil) {
        extensionContext?.cancelRequest(withError: error ?? ClientError.UserNotLogin())
    }

    private func channel(at indexPath: IndexPath) -> Channel? {
        let channel = displayChannels[indexPath.section]
        if channel.topicsEnabled {
            return channel.topics?[safe: indexPath.row]
        }

        return channel
    }
    private func resolveChannel(for cid: ChannelId) -> Channel? {
        for channel in channels {
            if channel.cid == cid {
                return channel
            }
            if let topic = channel.topics?.first(where: { $0.cid == cid }) {
                return topic
            }
        }
        return nil
    }

    private func presentShareErrorAlert(message: String, cancelOnDismiss: Bool = false) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            if cancelOnDismiss {
                self?.rejectShareRequest()
            }
        })
        present(alert, animated: true)
    }

    private func handOffPendingShareToHostApp(cid: ChannelId, parentCid: ChannelId?) {
        guard let scheme = openHostAppScheme, !scheme.isEmpty else {
            extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            return
        }

        var components = URLComponents()
        components.scheme = scheme
        components.host = "share"
        var queryItems = [URLQueryItem(name: "cid", value: cid.rawValue)]
        if let parentCid {
            queryItems.append(URLQueryItem(name: "parentCid", value: parentCid.rawValue))
        }
        components.queryItems = queryItems

        guard let handoffURL = components.url else {
            extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            return
        }

        openHostAppURL(handoffURL) { [weak self] opened in
            DispatchQueue.main.async {
                guard let self else { return }
                if opened {
                    self.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
                } else {
                    let alert = UIAlertController(
                        title: nil,
                        message: "Đã lưu vào hàng đợi gửi. Hãy mở ứng dụng để hoàn tất gửi.",
                        preferredStyle: .alert
                    )
                    alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
                        self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
                    })
                    self.present(alert, animated: true)
                }
            }
        }
    }

    private func openHostAppURL(_ url: URL, completion: @escaping (Bool) -> Void) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: completion)
                return
            }
            responder = current.next
        }
        completion(false)
    }
}
// MARK: - UISearchControllerDelegate
extension ShareViewController: UISearchControllerDelegate, UISearchResultsUpdating {
    public func updateSearchResults(for searchController: UISearchController) {
        searchText = searchController.searchBar.text

        debouncer.execute { [weak self] in
            self?.generateDisplayChannelList()
            self?.tableView.reloadData()
            self?.updateContentIfNeeded()
        }
    }
}
// MARK: - ForwardinMessageItemViewDelegate
extension ShareViewController: ShareItemViewDelegate {
    public func shareItemViewDidTapSendButton(_ view: ShareItemView, cid: ChannelId?) {
        guard let cid else { return }
        guard hasFinishedLoadingItems else {
            pendingSendCid = cid
            return
        }
        performSend(to: cid)
    }

    private func performSend(to cid: ChannelId) {
        guard !isSendingMessage else {
            return
        }
        guard isContentValid() else {
            presentShareErrorAlert(message: "Tệp chia sẻ vượt quá dung lượng cho phép.")
            return
        }
        let hasText = !content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !content.attachments.isEmpty || hasText else {
            presentShareErrorAlert(message: "Không thể đọc nội dung tệp chia sẻ. Vui lòng thử lại.")
            return
        }
        guard let client = controller?.client else {
            presentShareErrorAlert(message: "Phiên đăng nhập chưa sẵn sàng. Vui lòng mở ứng dụng và thử lại.")
            return
        }

        isSendingMessage = true
        tableView.reloadData()

        let selectedChannel = resolveChannel(for: cid)
        let parentCid = selectedChannel?.parentCid
        channelController = client.channelController(for: cid, parentId: parentCid)
        channelController?.delegate = self
        if client.config.isClientInActiveMode {
            channelController?.synchronize()
        }

        channelController?.createNewMessage(text: content.text, attachments: content.attachments) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }
                switch result {
                case .success(let messageId):
                    self.messageId = messageId
                    if !client.config.isClientInActiveMode {
                        self.handOffPendingShareToHostApp(cid: cid, parentCid: parentCid)
                    }
                case .failure:
                    self.isSendingMessage = false
                    self.tableView.reloadData()
                    self.presentShareErrorAlert(message: "Không thể lưu tin nhắn chia sẻ. Vui lòng thử lại.")
                }
            }
        }
    }
}

extension ShareViewController {
    private func createTableView() -> UITableView {
        let tableView = UITableView()
        tableView.register(components.shareTableViewCell.self)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.separatorStyle = .none
        tableView.backgroundColor = .systemBackground
        tableView.showsVerticalScrollIndicator = false
        tableView.dataSource = self
        tableView.delegate = self
        return tableView.withoutAutoresizingMaskConstraints
    }
}

public extension ShareViewController {
    public struct Content {
        /// The text of the input text view.
        public var text: String
        /// The attachments of the message.
        public var attachments: [AnyAttachmentPayload]
        /// The mentioned users in the message.
        public var mentionedUsers: Set<ChatUser>
        /// A boolean that check is mention all in the message.
        public var hasMentionedAll: Bool

        public init() {
            text = ""
            attachments = []
            mentionedUsers = []
            hasMentionedAll = false
        }
    }
}

public extension ClientError {
    public final class UserNotLogin: ClientError {}
}

class AttachmentLoadOperation: Foundation.Operation, @unchecked Sendable {
    private let provider: NSItemProvider
    private let stagingDirectory: URL?
    private let completion: (Result<(String?, AnyAttachmentPayload?), Error>) -> Void
    private let stateLock = NSLock()
    private var didComplete = false

    // KVO state
    private var _executing = false
    override var isExecuting: Bool {
        get { _executing }
        set {
            willChangeValue(for: \.isExecuting)
            _executing = newValue
            didChangeValue(for: \.isExecuting)
        }
    }

    private var _finished = false
    override var isFinished: Bool {
        get { _finished }
        set {
            willChangeValue(for: \.isFinished)
            _finished = newValue
            didChangeValue(for: \.isFinished)
        }
    }

    init(
        provider: NSItemProvider,
        stagingDirectory: URL? = nil,
        completion: @escaping (Result<(String?, AnyAttachmentPayload?), Error>) -> Void
    ) {
        self.provider = provider
        self.stagingDirectory = stagingDirectory
        self.completion = completion
        super.init()
    }

    override var isAsynchronous: Bool { true }

    private func completeOnce(_ outcome: Result<(String?, AnyAttachmentPayload?), Error>) {
        stateLock.lock()
        guard !didComplete else {
            stateLock.unlock()
            return
        }
        didComplete = true
        stateLock.unlock()
        completion(outcome)
        finish()
    }

    override func start() {
        if isCancelled {
            finish()
            return
        }

        isExecuting = true

        // 1. Image share (Photos / screenshots / image files)
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            loadImageItem()
            return
        }

        // 2. Movie / video share (Photos / video files)
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            loadMovieItem()
            return
        }

        // 3. Explicit file URL share (Apple Files app: PDF, MKV, ZIP, TXT, DOCX, etc.)
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            loadFileURLItem()
            return
        }

        // 4. Web URL share (Safari / other apps). If the URL happens to be a file URL, stage it as a file.
        if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { [weak self] url, error in
                guard let self else { return }
                guard let url else {
                    self.completeOnce(.failure(error ?? ClientError.AttachmentURLNotFound()))
                    return
                }
                if url.isFileURL {
                    do {
                        let stagedURL = try self.stageFileToSharedContainer(from: url, fallbackExtension: "bin")
                        let attachment = try self.getAttachment(from: stagedURL, type: .file, info: [:])
                        self.completeOnce(.success((nil, attachment)))
                    } catch {
                        self.completeOnce(.failure(error))
                    }
                } else {
                    self.completeOnce(.success((url.absoluteString, nil)))
                }
            }
            return
        }

        // 5. Plain text share (Notes / Safari selection)
        if provider.canLoadObject(ofClass: String.self) {
            _ = provider.loadObject(ofClass: String.self) { [weak self] text, error in
                guard let self else { return }
                if let error {
                    self.completeOnce(.failure(error))
                } else {
                    self.completeOnce(.success((text, nil)))
                }
            }
            return
        }

        // 6. Generic file/data fallback (e.g. MKV or custom UTIs exposed via UTType.data / UTType.item)
        if let fallbackType = provider.registeredTypeIdentifiers.first(where: {
            provider.hasItemConformingToTypeIdentifier($0)
        }) {
            loadGenericFileRepresentation(typeIdentifier: fallbackType)
            return
        }

        completeOnce(.failure(ClientError("Unsupported type")))
    }

    private func preferredImageTypeIdentifier() -> String {
        let concreteTypes = provider.registeredTypeIdentifiers.filter { identifier in
            identifier != UTType.image.identifier
                && identifier != "com.apple.uikit.image"
                && UTType(identifier)?.conforms(to: .image) == true
        }
        if let first = concreteTypes.first, UTType(first)?.conforms(to: .gif) == true {
            return first
        }
        let preferred: [UTType] = [.jpeg, .png, .webP]
        for target in preferred {
            if let match = concreteTypes.first(where: { UTType($0)?.conforms(to: target) == true }) {
                return match
            }
        }
        return concreteTypes.first ?? UTType.image.identifier
    }

    private func loadImageItem() {
        // Stream-copy via loadFileRepresentation to avoid loading multi-megabyte photos into Share Extension RAM.
        // Always validate the materialized file via ImageIO: when a third-party app shares an in-memory `UIImage`
        // under `public.image`, Foundation writes an `NSKeyedArchiver` binary plist (`bplist00`) named `image`
        // instead of failing into `loadItem`. Rejecting non-image files forces a clean fallback to `UIImage`.
        let preferredType = preferredImageTypeIdentifier()
        provider.loadFileRepresentation(forTypeIdentifier: preferredType) { [weak self] url, _ in
            guard let self else { return }
            if let url {
                do {
                    let stagedURL = try self.stageValidatedImageFile(from: url)
                    let attachment = try self.getAttachment(from: stagedURL, type: .image, info: [:])
                    self.completeOnce(.success((nil, attachment)))
                    return
                } catch {
                    // Fall through to loadItem / UIImage object fallback below.
                }
            }

            self.loadImageItemFallback()
        }
    }

    private func loadImageItemFallback() {
        provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { [weak self] item, error in
            guard let self else { return }
            var fallbackWebURL: URL?
            var lastError: Error? = error

            do {
                if let url = item as? URL {
                    if url.isFileURL {
                        let stagedURL = try self.stageValidatedImageFile(from: url)
                        let attachment = try self.getAttachment(from: stagedURL, type: .image, info: [:])
                        self.completeOnce(.success((nil, attachment)))
                        return
                    } else {
                        fallbackWebURL = url
                    }
                } else if let image = item as? UIImage {
                    let stagedURL = try self.stageUIImageToSharedContainer(image)
                    let attachment = try self.getAttachment(from: stagedURL, type: .image, info: [:])
                    self.completeOnce(.success((nil, attachment)))
                    return
                } else if let data = item as? Data {
                    let stagedURL = try self.stageValidatedImageData(data)
                    let attachment = try self.getAttachment(from: stagedURL, type: .image, info: [:])
                    self.completeOnce(.success((nil, attachment)))
                    return
                }
            } catch {
                lastError = error
            }

            self.loadImageObjectFallback(fallbackWebURL: fallbackWebURL, fallbackError: lastError)
        }
    }

    private func loadImageObjectFallback(fallbackWebURL: URL?, fallbackError: Error?) {
        if provider.canLoadObject(ofClass: UIImage.self) {
            _ = provider.loadObject(ofClass: UIImage.self) { [weak self] object, error in
                guard let self else { return }
                if let image = object as? UIImage {
                    do {
                        let stagedURL = try self.stageUIImageToSharedContainer(image)
                        let attachment = try self.getAttachment(from: stagedURL, type: .image, info: [:])
                        self.completeOnce(.success((nil, attachment)))
                        return
                    } catch {
                        if let fallbackWebURL {
                            self.completeOnce(.success((fallbackWebURL.absoluteString, nil)))
                        } else {
                            self.completeOnce(.failure(error))
                        }
                        return
                    }
                }
                if let fallbackWebURL {
                    self.completeOnce(.success((fallbackWebURL.absoluteString, nil)))
                } else {
                    self.completeOnce(.failure(error ?? fallbackError ?? ClientError.AttachmentURLNotFound()))
                }
            }
            return
        }

        if let fallbackWebURL {
            completeOnce(.success((fallbackWebURL.absoluteString, nil)))
        } else {
            completeOnce(.failure(fallbackError ?? ClientError.AttachmentURLNotFound()))
        }
    }

    private func loadMovieItem() {
        provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { [weak self] url, error in
            guard let self else { return }
            guard let url else {
                self.completeOnce(.failure(error ?? ClientError.AttachmentURLNotFound()))
                return
            }
            do {
                let stagedURL = try self.stageFileToSharedContainer(from: url, fallbackExtension: "mp4")
                let fileType = AttachmentFileType(ext: stagedURL.pathExtension)
                let attachment = try self.getAttachment(from: stagedURL, type: fileType.isVideo ? .video : .file, info: [:])
                self.completeOnce(.success((nil, attachment)))
            } catch {
                self.completeOnce(.failure(error))
            }
        }
    }

    private func loadFileURLItem() {
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] item, error in
            guard let self else { return }
            if let fileURL = item as? URL {
                do {
                    // Stage immediately with security-scoped access into the shared App Group container.
                    // A file-URL share carries document intent (.file) so download-only behavior is preserved.
                    let stagedURL = try self.stageFileToSharedContainer(from: fileURL, fallbackExtension: "bin")
                    let attachment = try self.getAttachment(from: stagedURL, type: .file, info: [:])
                    self.completeOnce(.success((nil, attachment)))
                    return
                } catch {
                    // Fall back to loadFileRepresentation below if direct URL copy fails.
                }
            }
            self.loadGenericFileRepresentation(typeIdentifier: UTType.item.identifier, fallbackError: error)
        }
    }

    private func loadGenericFileRepresentation(typeIdentifier: String, fallbackError: Error? = nil) {
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, error in
            guard let self else { return }
            guard let url else {
                self.completeOnce(.failure(error ?? fallbackError ?? ClientError.AttachmentURLNotFound()))
                return
            }
            do {
                let stagedURL = try self.stageFileToSharedContainer(from: url, fallbackExtension: "bin")
                let attachment = try self.getAttachment(from: stagedURL, type: .file, info: [:])
                self.completeOnce(.success((nil, attachment)))
            } catch {
                self.completeOnce(.failure(error))
            }
        }
    }

    private func stageFileToSharedContainer(from sourceURL: URL, fallbackExtension: String) throws -> URL {
        guard sourceURL.isFileURL else {
            throw ClientError.AttachmentURLNotFound()
        }
        let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
        let resolvedURL = sourceURL.resolvingSymlinksInPath()
        let didStartResolvedAccess = resolvedURL != sourceURL && resolvedURL.startAccessingSecurityScopedResource()
        defer {
            if didStartResolvedAccess {
                resolvedURL.stopAccessingSecurityScopedResource()
            }
            if didStartAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let baseDir = stagingDirectory ?? FileManager.default.temporaryDirectory
        let itemDir = baseDir.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)

        let rawName = sourceURL.lastPathComponent.isEmpty
            ? sanitizedSuggestedName(fallbackExtension: fallbackExtension)
            : sourceURL.lastPathComponent
        let destURL = itemDir.appendingPathComponent(rawName)
        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.copyItem(at: resolvedURL, to: destURL)
        return destURL
    }

    private func stageValidatedImageFile(from sourceURL: URL) throws -> URL {
        guard sourceURL.isFileURL else {
            throw ClientError.AttachmentURLNotFound()
        }
        let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
        let resolvedURL = sourceURL.resolvingSymlinksInPath()
        let didStartResolvedAccess = resolvedURL != sourceURL && resolvedURL.startAccessingSecurityScopedResource()
        defer {
            if didStartResolvedAccess {
                resolvedURL.stopAccessingSecurityScopedResource()
            }
            if didStartAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard let imageSource = CGImageSourceCreateWithURL(resolvedURL as CFURL, nil),
              CGImageSourceGetCount(imageSource) > 0,
              let rawType = CGImageSourceGetType(imageSource) as String?,
              let detectedType = UTType(rawType),
              detectedType.conforms(to: .image) else {
            throw ClientError("Invalid image representation")
        }

        let baseDir = stagingDirectory ?? FileManager.default.temporaryDirectory
        let itemDir = baseDir.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)

        if let directExtension = Self.webSafeImageExtension(for: detectedType) {
            let fileName = sanitizedImageFileName(
                preferredName: sourceURL.lastPathComponent,
                requiredExtension: directExtension
            )
            let destURL = itemDir.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.copyItem(at: resolvedURL, to: destURL)
            return destURL
        }

        // Normalize non-web formats (e.g. HEIC/HEIF/TIFF/AVIF/BMP) to JPEG via ImageIO
        // so iOS, Android, and Web viewers can all decode the original and E2EE preview cleanly.
        let fileName = sanitizedImageFileName(
            preferredName: sourceURL.lastPathComponent,
            requiredExtension: "jpg"
        )
        let destURL = itemDir.appendingPathComponent(fileName)
        if try transcodeImageSourceToJPEG(imageSource, to: destURL) {
            return destURL
        }
        if let image = UIImage(contentsOfFile: resolvedURL.path),
           let jpegData = image.jpegData(compressionQuality: 0.9) {
            try jpegData.write(to: destURL, options: .atomic)
            return destURL
        }
        throw ClientError("Unable to normalize shared image")
    }

    private func stageValidatedImageData(_ data: Data) throws -> URL {
        if let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
           CGImageSourceGetCount(imageSource) > 0,
           let rawType = CGImageSourceGetType(imageSource) as String?,
           let detectedType = UTType(rawType),
           detectedType.conforms(to: .image) {
            if let directExtension = Self.webSafeImageExtension(for: detectedType) {
                let fileName = sanitizedImageFileName(
                    preferredName: provider.suggestedName,
                    requiredExtension: directExtension
                )
                return try stageDataToSharedContainer(data, fileName: fileName)
            }

            let baseDir = stagingDirectory ?? FileManager.default.temporaryDirectory
            let itemDir = baseDir.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
            try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
            let fileName = sanitizedImageFileName(
                preferredName: provider.suggestedName,
                requiredExtension: "jpg"
            )
            let destURL = itemDir.appendingPathComponent(fileName)
            if try transcodeImageSourceToJPEG(imageSource, to: destURL) {
                return destURL
            }
        }

        // Some providers hand back NSKeyedArchiver-encoded UIImage bytes as `Data`.
        if let archivedImage = try? NSKeyedUnarchiver.unarchivedObject(ofClass: UIImage.self, from: data) {
            return try stageUIImageToSharedContainer(archivedImage)
        }

        throw ClientError("Invalid image data")
    }

    private func stageUIImageToSharedContainer(_ image: UIImage) throws -> URL {
        if Self.imageHasAlphaChannel(image), let pngData = image.pngData() {
            let fileName = sanitizedImageFileName(
                preferredName: provider.suggestedName,
                requiredExtension: "png"
            )
            return try stageDataToSharedContainer(pngData, fileName: fileName)
        }
        if let jpegData = image.jpegData(compressionQuality: 0.9) {
            let fileName = sanitizedImageFileName(
                preferredName: provider.suggestedName,
                requiredExtension: "jpg"
            )
            return try stageDataToSharedContainer(jpegData, fileName: fileName)
        }
        if let pngData = image.pngData() {
            let fileName = sanitizedImageFileName(
                preferredName: provider.suggestedName,
                requiredExtension: "png"
            )
            return try stageDataToSharedContainer(pngData, fileName: fileName)
        }
        throw ClientError.AttachmentURLNotFound()
    }

    private func transcodeImageSourceToJPEG(_ imageSource: CGImageSource, to destURL: URL) throws -> Bool {
        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        guard let destination = CGImageDestinationCreateWithURL(
            destURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.9
        ]
        CGImageDestinationAddImageFromSource(destination, imageSource, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(destination),
              let attrs = try? FileManager.default.attributesOfItem(atPath: destURL.path),
              let fileSize = attrs[.size] as? NSNumber,
              fileSize.intValue > 0 else {
            try? FileManager.default.removeItem(at: destURL)
            return false
        }
        return true
    }

    private static func webSafeImageExtension(for type: UTType) -> String? {
        if type.conforms(to: .jpeg) { return "jpg" }
        if type.conforms(to: .png) { return "png" }
        if type.conforms(to: .gif) { return "gif" }
        if type.conforms(to: .webP) { return "webp" }
        return nil
    }

    private static func imageHasAlphaChannel(_ image: UIImage) -> Bool {
        guard let alphaInfo = image.cgImage?.alphaInfo else { return false }
        switch alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
            return true
        default:
            return false
        }
    }

    private func sanitizedImageFileName(preferredName: String?, requiredExtension: String) -> String {
        let candidate = (preferredName ?? provider.suggestedName ?? "")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else {
            return "\(UUID().uuidString.lowercased()).\(requiredExtension)"
        }
        let nsCandidate = candidate as NSString
        let currentExt = nsCandidate.pathExtension.lowercased()
        if currentExt == requiredExtension.lowercased()
            || (requiredExtension == "jpg" && currentExt == "jpeg") {
            return candidate
        }
        let baseName = currentExt.isEmpty ? candidate : nsCandidate.deletingPathExtension
        let safeBase = baseName.isEmpty ? UUID().uuidString.lowercased() : baseName
        return "\(safeBase).\(requiredExtension)"
    }

    private func stageDataToSharedContainer(_ data: Data, fileName: String) throws -> URL {
        let baseDir = stagingDirectory ?? FileManager.default.temporaryDirectory
        let itemDir = baseDir.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
        let destURL = itemDir.appendingPathComponent(fileName)
        try data.write(to: destURL, options: .atomic)
        return destURL
    }

    private func sanitizedSuggestedName(fallbackExtension: String) -> String {
        if let suggested = provider.suggestedName, !suggested.isEmpty {
            let cleaned = suggested
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            if (cleaned as NSString).pathExtension.isEmpty {
                return "\(cleaned).\(fallbackExtension)"
            }
            return cleaned
        }
        return "\(UUID().uuidString.lowercased()).\(fallbackExtension)"
    }

    /// Creates an attachment from the given URL
    /// - Parameters:
    ///   - url: The URL of the attachment
    ///   - type: The type of the attachment
    ///   - info: The metadata of the attachment
    open func getAttachment(
        from url: URL,
        type: AttachmentType,
        info: [LocalAttachmentInfoKey: Any]
    ) throws -> AnyAttachmentPayload {
        let fileSize = try AttachmentFile(url: url, fileSize: nil).size

//        let maxAttachmentSize = maxAttachmentSize(for: type)
//        guard fileSize <= maxAttachmentSize else {
//            throw AttachmentValidationError.maxFileSizeExceeded
//        }

        var localMetadata = AnyAttachmentLocalMetadata()
        localMetadata.fileSize = Int(fileSize)

        if type == .image {
            if let size = imageSize(from: url), size.width > 0, size.height > 0 {
                localMetadata.originalResolution = (
                    width: Double(size.width),
                    height: Double(size.height)
                )
            }
            if let mimeType = detectedImageMimeType(at: url) {
                localMetadata.mimeType = mimeType
            }
        }

        let attachment = try AnyAttachmentPayload(
            localFileURL: url,
            attachmentType: type,
            localMetadata: localMetadata
        )
        return attachment
    }

    private func finish() {
        isExecuting = false
        isFinished = true
    }

    private func detectedImageMimeType(at url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let rawType = CGImageSourceGetType(source) as String? else {
            return nil
        }
        return UTType(rawType)?.preferredMIMEType
    }

    func imageSize(from url: URL) -> CGSize? {
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = properties[kCGImagePropertyPixelHeight] as? CGFloat {
            let orientation = (properties[kCGImagePropertyOrientation] as? UInt32)
                ?? ((properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFOrientation] as? UInt32)
            if let orientation, (5...8).contains(orientation) {
                return CGSize(width: height, height: width)
            }
            return CGSize(width: width, height: height)
        }

        return nil
    }
}
