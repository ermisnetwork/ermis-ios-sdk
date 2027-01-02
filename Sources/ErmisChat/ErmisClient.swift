//
// Copyright 2025 Ermis Inc.
//

import AVFoundation
import Combine
import CoreData
import CryptoKit
import Foundation
import ErmisShared

/// Controls whether logout preserves or destroys the authenticated user's local cache.
public enum LogoutLocalDataPolicy: Equatable {
    /// Clear authentication/runtime state while retaining user-scoped messages, cursors and MLS state.
    case preserve
    /// Explicitly destroy the current user's Core Data cache, MLS provider, device ID and cursors.
    case purgeCurrentUser
}

/// The root object representing a Ermis Chat.
///
/// Typically, an app contains just one instance of `ErmisClient`. However, it's possible to have multiple instances if your use
/// case requires it.
public class ErmisClient {
    #if DEBUG
    /// Owner-operated read-only diagnostics. Emits hashes and public scope only,
    /// never plaintext, ciphertext, tokens, native providers or database paths.
    public func captureMlsQueuedMessageEvidence(messageId: String, cid: String) {
        guard UUID(uuidString: messageId) != nil, cid.contains(":uhm-test-") else { return }
        databaseContainer.viewContext.perform { [weak self] in
            guard let self else { return }
            var result: [String: Any] = ["message_id": messageId, "cid": cid, "found": false]
            if let row = self.databaseContainer.viewContext.message(id: messageId), row.cid == cid {
                func hash(_ data: Data) -> String { Data(SHA256.hash(data: data)).map { String(format: "%02x", $0) }.joined() }
                result["found"] = true
                result["intent_sha256"] = hash(Data(row.text.utf8))
                result["ciphertext_sha256"] = row.encryptedData.map(hash) ?? "absent"
                result["ciphertext_bytes"] = row.encryptedData?.count ?? 0
                result["epoch"] = row.mlsEpoch
                result["generation"] = row.mlsGroupGeneration
                result["local_state"] = row.localMessageState?.rawValue ?? "sent"
            }
            guard let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                  let bytes = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return }
            try? bytes.write(to: root.appendingPathComponent("mls-queued-message-evidence.json"), options: .atomic)
        }
    }
    #endif

    private let archiveOwnerLock = NSLock()
    public var sessionSyncProgress: SessionSyncProgress { e2eRepository.sessionProgress }
    /// Opt-in sync & startup baseline telemetry collector (`CP05_5`, `#15-metrics`).
    /// Zero default log spam; use `addObserver`, `snapshot()`, `exportJSON()`, or `reset()`.
    public let syncStartupTelemetry = SyncStartupTelemetry()
    private let telemetryLifecycleLock = NSLock()
    private var hasPreviouslyConnectedInSession = false
    private var hasPendingLoginAuthSession = false

    public var archiveRecovery: E2eeArchiveRecovery? {
        archiveOwnerLock.lock(); defer { archiveOwnerLock.unlock() }
        guard config.e2eeMlsRolloutControls.epochArchiveEnabled, let userId = currentUserId, let root = config.resolvedLocalStorageFolderURL else { return nil }
        if let existing = e2eRepository.archiveRecovery { return existing }
        let namespaceInput = "\(config.endpointEnviroment.baseURL.absoluteString)|\(config.apiKey.apiKeyString)|\(projectId)|\(userId)|\(mlsClient.currentDeviceId ?? "")"
        let namespace = Data(CryptoKit.SHA256.hash(data: Data(namespaceInput.utf8))).map { String(format: "%02x", $0) }.joined()
        do {
            let historyOwner = e2eRepository.captureHistorySessionOwner()
            let owner = try E2eeArchiveRecovery(namespace: namespace, root: root, userId: userId, api: apiClient,
                isCurrentAccount: { [weak self] in self?.currentUserId == userId },
                generation: { [weak e2eRepository] cid in guard let repository = e2eRepository else { throw E2eeArchiveError.sessionEnded }; return try repository.archiveGeneration(for: cid) },
                apply: { [weak e2eRepository] cid, generation, archive, snapshot, message in
                    guard let repository = e2eRepository else { throw E2eeArchiveError.sessionEnded }
                    try repository.applyArchivedApplication(scopeCid: cid, generation: generation, archive: archive, snapshot: snapshot, envelope: message)
                }, applyPage: { [weak e2eRepository] cid, generation, archive, snapshot, message in
                    guard let repository = e2eRepository else { throw E2eeArchiveError.sessionEnded }; try historyOwner()
                    try repository.applyArchivedApplication(scopeCid: cid, generation: generation, archive: archive, snapshot: snapshot, envelope: message,
                        historicalPage: true, pageOwner: historyOwner)
                }, onUnlocked: { [weak e2eRepository] in e2eRepository?.retryRequestedHistoryPage(afterUnlock: true) })
            e2eRepository.archiveRecovery = owner
            Task { await owner.resume() }
            return owner
        } catch { log.error("archive_recovery stage=initialize_failed reason=storage_or_key", subsystems: .mls); return nil }
    }

    /// Replay/repair live MLS first, then restore historical application messages.
    public func repairEncryptedChannel(_ cid: ChannelId) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            e2eRepository.repairLiveScope(cid) { state in
                if [.ready, .recovered, .historyIncomplete].contains(state) { continuation.resume() }
                else { continuation.resume(throwing: E2eeArchiveError.invalidData) }
            }
        }
        guard let archiveRecovery else { throw E2eeArchiveError.invalidData }
        _ = try await archiveRecovery.retryBlockedArchiveUploads(cid: cid.rawValue)
        try await archiveRecovery.repairRecoveryChannel(cid: cid.rawValue)
    }

    /// The `UserId` of the currently logged in user.
    public var currentUserId: UserId? {
        authenticationRepository.currentUserId
    }

    /// The token of the current user.
    var currentToken: Token? {
        authenticationRepository.currentToken
    }

    public var chainId: Int?
    public var clientId: String?
    public private(set) var projectId: String

    var rootProjectid: String

    /// The current connection status of the client.
    ///
    /// To observe changes in the connection status, create an instance of `ConnectionController`, and use it to receive
    /// callbacks when the connection status changes.
    ///
    public var connectionStatus: ConnectionStatus {
        connectionRepository.connectionStatus
    }

    /// The config object of the `ErmisClient` instance.
    ///
    /// This value can't be mutated and can only be set when initializing a new `ErmisClient` instance.
    ///
    public let config: ErmisClientConfig

    /// A `Worker` represents a single atomic piece of functionality.
    ///
    /// `ErmisClient` initializes a set of background workers that keep observing the current state of the system and perform
    /// work if needed (i.e. when a new message pending sent appears in the database, a worker tries to send it.)
    private(set) var backgroundWorkers: [Worker] = []

    /// Keeps a weak reference to the active channel list controllers to ensure a proper recovery when coming back online
    private(set) var activeChannelListControllers = ThreadSafeWeakCollection<ChannelListController>()
    private(set) var activeChannelControllers = ThreadSafeWeakCollection<ChannelController>()

    /// Background worker that takes care about client connection recovery when the Internet comes back OR app transitions from background to foreground.
    private(set) var connectionRecoveryHandler: ConnectionRecoveryHandler?

    /// The same monitor used by connection recovery; cached reads must not infer offline from a timeout.
    private(set) var internetConnection: InternetConnection?

    /// The notification center used to send and receive notifications about incoming events.
    private(set) var eventNotificationCenter: EventNotificationCenter

    var notificationTokenProvider: NotificationTokenProviding

    /// The registry that contains all the attachment payloads associated with their attachment types.
    /// For the meantime this is a static property to avoid breaking changes. On v5, this can be changed.
    private(set) static var attachmentTypesRegistry: [AttachmentType: AttachmentPayload.Type] = [
        .image: ImageAttachmentPayload.self,
        .video: VideoAttachmentPayload.self,
        .audio: AudioAttachmentPayload.self,
        .file: FileAttachmentPayload.self,
        .voiceRecording: VoiceRecordingAttachmentPayload.self
    ]

    let connectionRepository: ConnectionRepository

    let authenticationRepository: AuthenticationRepository

    let messageRepository: MessageRepository

    let offlineRequestsRepository: OfflineRequestsRepository

    let syncRepository: SyncRepository

    let callRepository: CallRepository

    let channelRepository: ChannelRepository

    let walletRepository: WalletRepository

    let e2eRepository: E2eRepository

    /// Shared unified sync scheduler coordinating global sync, channel sync, and E2EE scope sync (`B07`).
    public let unifiedSyncScheduler: UnifiedSyncScheduler

    let mlsClient: MlsClient

    /// One SDK-owned background transfer session for this app/environment. It is intentionally
    /// shared across accounts; durable opaque task mappings preserve account isolation.
    let e2eeAttachmentTransferCoordinator: E2eeBackgroundTransferCoordinator?

    /// User-initiated full-download fallback for E2EE originals. It is separate from the upload
    /// worker and never holds the MLS mutation executor while performing network or file I/O.
    private lazy var e2eeAttachmentOriginalDownloadCoordinator =
        E2eeAttachmentOriginalDownloadCoordinator(
            apiClient: apiClient,
            database: databaseContainer,
            ciphertextDirectory: config.e2eeAttachmentStorageFolderURL?
                .appendingPathComponent("OriginalDownloads", isDirectory: true),
            durableCiphertextProvider: { [weak self] input in
                guard let self,
                      let accountId = self.currentUserId,
                      let transferCoordinator = self.e2eeAttachmentTransferCoordinator else {
                    throw E2eeAttachmentOriginalDownloadError.backgroundTransferUnavailable
                }

                let lease = try await transferCoordinator.acquireVerifiedBackgroundCiphertext(
                    accountId: accountId,
                    cid: input.cid.rawValue,
                    attachmentId: input.attachmentId,
                    assetId: input.assetId,
                    expectedCiphertextSize: Int64(clamping: input.expectedCiphertextBytes),
                    expectedCiphertextSha256: input.expectedCiphertextSha256,
                    requestProvider: { [weak self] in
                        guard let self else {
                            throw E2eeAttachmentOriginalDownloadError.backgroundTransferUnavailable
                        }
                        let grant = try await self.apiClient.e2eeAttachmentDownloadGrant(
                            cid: input.cid,
                            attachmentId: input.attachmentId,
                            assetId: input.assetId
                        )
                        var request = URLRequest(url: grant.downloadURL)
                        request.httpMethod = "GET"
                        return request
                    },
                    progress: { completed, total in
                        input.progress(.init(
                            phase: .downloading,
                            completedCiphertextBytes: UInt64(clamping: completed),
                            totalCiphertextBytes: UInt64(clamping: total)
                        ))
                    }
                )
                return .init(localURL: lease.localURL) {
                    await lease.consume()
                }
            }
        )

    private let channelAttachmentsCacheLock = NSLock()
    private var standardChannelAttachmentsCache: [String: (fetchedAt: Date, items: [ChannelAttachmentPayload])] = [:]
    var e2eeChannelAttachmentsPage1Cache: [String: (fetchedAt: Date, page: E2eeChannelAttachmentListPage)] = [:]
    static let channelAttachmentsCacheTTL: TimeInterval = 60
    private var channelAttachmentsEventObserver: NSObjectProtocol?
    private var blockedUsersNotificationObserver: NSObjectProtocol?

    func clearChannelAttachmentsCaches() {
        channelAttachmentsCacheLock.withLock {
            standardChannelAttachmentsCache.removeAll()
            e2eeChannelAttachmentsPage1Cache.removeAll()
        }
    }

    func invalidateChannelAttachmentsCaches(for cid: ChannelId) {
        let prefix = "\(cid.rawValue)|"
        channelAttachmentsCacheLock.withLock {
            standardChannelAttachmentsCache = standardChannelAttachmentsCache.filter { !$0.key.hasPrefix(prefix) }
            e2eeChannelAttachmentsPage1Cache.removeValue(forKey: cid.rawValue)
        }
    }

    func cachedE2eeChannelAttachmentsFirstPage(for cid: ChannelId) -> E2eeChannelAttachmentListPage? {
        let now = Date()
        return channelAttachmentsCacheLock.withLock {
            guard let entry = e2eeChannelAttachmentsPage1Cache[cid.rawValue],
                  now.timeIntervalSince(entry.fetchedAt) < Self.channelAttachmentsCacheTTL else {
                return nil
            }
            return entry.page
        }
    }

    func storeE2eeChannelAttachmentsFirstPage(_ page: E2eeChannelAttachmentListPage, for cid: ChannelId) {
        let now = Date()
        channelAttachmentsCacheLock.withLock {
            e2eeChannelAttachmentsPage1Cache[cid.rawValue] = (fetchedAt: now, page: page)
        }
    }

    func invalidateE2eeChannelAttachmentsFirstPage(for cid: ChannelId) {
        channelAttachmentsCacheLock.withLock {
            e2eeChannelAttachmentsPage1Cache.removeValue(forKey: cid.rawValue)
        }
    }

    func makeMessagesPaginationStateHandler() -> MessagesPaginationStateHandling {
        MessagesPaginationStateHandler()
    }

    /// The `APIClient` instance `Client` uses to communicate with Ermis REST API.
    let apiClient: APIClient

    /// The `WebSocketClient` instance `Client` uses to communicate with Ermis WS servers.
    let webSocketClient: WebSocketClient?

    /// The `DatabaseContainer` instance `Client` uses to store and cache data.
    let databaseContainer: DatabaseContainer

    /// Used as a bridge to communicate between the host app and the notification extension. Holds the state for the app lifecycle.
    let extensionLifecycle: NotificationExtensionLifecycle

    /// The environment object containing all dependencies of this `Client` instance.
    private let environment: Environment

    /// The default configuration of URLSession to be used for both the `APIClient` and `WebSocketClient`. It contains all
    /// required header auth parameters to make a successful request.
    private var urlSessionConfiguration: URLSessionConfiguration

    /// Creates a new instance of `ErmisClient`.
    /// - Parameter config: The config object for the `Client`. See `ErmisClientConfig` for all configuration options.
    public convenience init(
        config: ErmisClientConfig,
        token: Token?,
        notificationTokenProvider: NotificationTokenProviding?
    ) {
        var resolvedConfig = config
        if resolvedConfig.localStorageScope == .automatic {
            resolvedConfig.localStorageScope = token.map { .user($0.userId) } ?? .inMemory
        }
        var environment = Environment()

        if !resolvedConfig.isClientInActiveMode {
            environment.webSocketClientBuilder = nil
        }

        self.init(
            config: resolvedConfig,
            clientId: token?.clientId,
            projectId: token?.projectId ?? "",
            rootProjectId: token?.projectId ?? "",
            chainId: token?.chainId,
            environment: environment,
            notificationTokenProvider: notificationTokenProvider ?? DefaultNotificationTokenProvider(config: resolvedConfig),
            factory: .init(config: resolvedConfig, environment: environment)
        )

        if let token {
            authenticationRepository.setToken(token: token, completeTokenWaiters: true)
        }
    }

    /// Creates a new instance `ErmisClient`.
    ///
    /// - Parameters:
    ///   - config: The config object for the `ErmisClient`.
    ///   - environment: An object with all external dependencies the new `ErmisClient` instance should use.
    ///   - factory: A factory component to help creating all `ErmisClient` dependencies.
    init(
        config: ErmisClientConfig,
        clientId: String?,
        projectId: String,
        rootProjectId: String,
        chainId: Int?,
        environment: Environment,
        notificationTokenProvider: NotificationTokenProviding,
        factory: ErmisClientFactory
    ) {
        self.config = config
        self.clientId = clientId
        self.projectId = projectId
        self.rootProjectid = rootProjectId
        self.chainId = chainId
        self.environment = environment
        if !Bundle.main.isAppExtension {
            // Playback plaintext belongs to a process-local gallery session. A previous process
            // cannot still own it, so remove stale files eagerly even if this launch never opens
            // an attachment. The cleanup helper is safe when multiple clients share a process.
            try? E2eeAttachmentOriginalDownloadCoordinator.cleanupStalePlaintextAtMainAppLaunch()
        }
        let allowLegacyAdoption = config.allowsLegacyProductionStorageAdoption
        let deviceIdStore = MlsDeviceIdStore(
            applicationGroupIdentifier: config.applicationGroupIdentifier,
            storageNamespace: config.effectiveStorageNamespace,
            allowLegacyProductionFallback: allowLegacyAdoption
        )
        let hasExplicitStorageNamespace = config.localStorageNamespace?.isEmpty == false
        let resolvedDefaults = config.resolvedUserDefaults
        let legacyDefaultsForMigration: UserDefaults? = allowLegacyAdoption
            ? (config.applicationGroupIdentifier.flatMap(UserDefaults.init(suiteName:)) ?? .standard)
            : nil
        let legacyMlsRoots: [URL] = allowLegacyAdoption
            ? [config.unscopedMlsStorageFolderURL, config.unscopedLocalStorageFolderURL].compactMap { $0 }
            : []
        let mlsClient = MlsClient(
            storageFolderURL: config.mlsStorageFolderURL,
            legacyStorageFolderURLs: legacyMlsRoots,
            applicationGroupIdentifier: config.applicationGroupIdentifier,
            deviceIdStore: deviceIdStore,
            userDefaults: resolvedDefaults,
            importLegacyStorage: allowLegacyAdoption,
            storageIsolationAvailable: !hasExplicitStorageNamespace || (config.namespacedUserDefaults != nil && config.mlsStorageFolderURL != nil),
            allowExpiredJoinTreeLeaves: config.e2eeAllowExpiredJoinTreeLeaves,
            storageScopeConfig: config.storageScopeConfig,
            legacyDefaultsForMigration: legacyDefaultsForMigration
        )
        let e2eeAttachmentTransferCoordinator: E2eeBackgroundTransferCoordinator?
        if !Bundle.main.isAppExtension,
           let transferRootURL = config.e2eeAttachmentStorageFolderURL {
            let descriptor = E2eeBackgroundSessionDescriptor(
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "network.ermis.host",
                endpoint: config.endpointEnviroment.baseURL,
                applicationGroupIdentifier: config.applicationGroupIdentifier
            )
            e2eeAttachmentTransferCoordinator = E2eeBackgroundTransferCoordinatorRegistry.coordinator(
                descriptor: descriptor,
                rootURL: transferRootURL,
                applicationGroupIdentifier: config.applicationGroupIdentifier
            )
        } else {
            e2eeAttachmentTransferCoordinator = nil
        }

        urlSessionConfiguration = factory.makeUrlSessionConfiguration()
        var apiClientEncoder = factory.makeApiClientRequestEncoder()
        var webSocketEncoder = factory.makeWebSocketRequestEncoder()
        apiClientEncoder.deviceIdStore = deviceIdStore
        webSocketEncoder.deviceIdStore = deviceIdStore
        let databaseContainer = factory.makeDatabaseContainer()
        let apiClient = factory.makeApiClient(
            encoder: apiClientEncoder,
            urlSessionConfiguration: urlSessionConfiguration
        )
        let eventNotificationCenter = factory.makeEventNotificationCenter(
            databaseContainer: databaseContainer,
            currentUserId: {
                nil
            }
        )

        let unifiedSyncScheduler = UnifiedSyncScheduler(config: config.unifiedSyncSchedulerConfig)
        let e2eRepository = environment.e2eRepositoryBuilder(
            databaseContainer,
            eventNotificationCenter,
            mlsClient,
            apiClient
        )
        e2eRepository.unifiedSyncScheduler = unifiedSyncScheduler
        e2eRepository.unifiedSyncSchedulerEnabled = config.unifiedSyncSchedulerEnabled
        e2eRepository.batchExternalJoinConfig = config.batchExternalJoinConfig
        e2eRepository.mlsRolloutControls = config.e2eeMlsRolloutControls
        
        let messageRepository = environment.messageRepositoryBuilder(
            databaseContainer,
            apiClient,
            e2eRepository
        )
        let offlineRequestsRepository = environment.offlineRequestsRepositoryBuilder(
            messageRepository,
            databaseContainer,
            apiClient,
            config.queuedActionsMaxHoursThreshold
        )
        let syncRepository = environment.syncRepositoryBuilder(
            config,
            offlineRequestsRepository,
            databaseContainer,
            apiClient
        )
        syncRepository.unifiedSyncScheduler = unifiedSyncScheduler
        let webSocketClient = factory.makeWebSocketClient(
            requestEncoder: webSocketEncoder,
            urlSessionConfiguration: urlSessionConfiguration,
            eventNotificationCenter: eventNotificationCenter,
            rootProjectId: rootProjectId
        )

        let connectionRepository = environment.connectionRepositoryBuilder(
            config.isClientInActiveMode,
            webSocketClient,
            apiClient,
            environment.timerType,
            config.apiKey.apiKeyString
        )
        let authRepository = environment.authenticationRepositoryBuilder(
            apiClient,
            databaseContainer,
            connectionRepository,
            environment.tokenExpirationRetryStrategy,
            projectId,
            environment.timerType
        )
        authRepository.configureDeviceIdStore(deviceIdStore)
        mlsClient.deviceBindingDidChange = { [weak authRepository] in
            authRepository?.configureDeviceIdStore(deviceIdStore)
        }

        let walletRepository = environment.walletRepositoryBuilder(
            databaseContainer,
            apiClient,
            config.apiKey
        )

        self.databaseContainer = databaseContainer
        self.apiClient = apiClient
        self.webSocketClient = webSocketClient
        self.eventNotificationCenter = eventNotificationCenter
        self.offlineRequestsRepository = offlineRequestsRepository
        self.connectionRepository = connectionRepository
        self.messageRepository = messageRepository
        self.syncRepository = syncRepository
        self.walletRepository = walletRepository
        self.e2eRepository = e2eRepository
        self.unifiedSyncScheduler = unifiedSyncScheduler
        self.notificationTokenProvider = notificationTokenProvider
        self.mlsClient = mlsClient
        self.e2eeAttachmentTransferCoordinator = e2eeAttachmentTransferCoordinator
        authenticationRepository = authRepository
        extensionLifecycle = environment.extensionLifecycleBuilder(config.applicationGroupIdentifier)
        callRepository = environment.callRepositoryBuilder(apiClient)
        channelRepository = environment.channelRepositoryBuilder(
            databaseContainer,
            apiClient
        )

        self.messageRepository.isNetworkAvailable = { [weak self] in
            self?.internetConnection?.status != .unavailable
        }

        apiClient.syncStartupTelemetry = syncStartupTelemetry
        mlsClient.syncStartupTelemetry = syncStartupTelemetry
        e2eRepository.syncStartupTelemetry = syncStartupTelemetry
        messageRepository.syncStartupTelemetry = syncStartupTelemetry
        channelRepository.syncStartupTelemetry = syncStartupTelemetry

        authRepository.delegate = self
        apiClientEncoder.connectionProviderDelegate = self
        webSocketEncoder.connectionProviderDelegate = self
        webSocketClient?.connectionStateDelegate = self

        setupTokenRefresher()
        setupOfflineRequestQueue()
        setupConnectionRecoveryHandler(with: environment)
        channelAttachmentsEventObserver = eventNotificationCenter.addObserver(
            forName: .NewEventReceived,
            object: eventNotificationCenter,
            queue: nil
        ) { [weak self] notification in
            guard let self, let event = notification.event else { return }
            switch event {
            case let e as MessageNewEvent:
                self.invalidateChannelAttachmentsCaches(for: e.cid)
            case let e as NotificationMessageNewEvent:
                self.invalidateChannelAttachmentsCaches(for: e.cid)
            case let e as MessageUpdatedEvent:
                self.invalidateChannelAttachmentsCaches(for: e.cid)
            case let e as MessageDeletedEvent:
                self.invalidateChannelAttachmentsCaches(for: e.cid)
            case let e as ChannelTruncatedEvent:
                self.invalidateChannelAttachmentsCaches(for: e.cid)
            case let e as MemberUpdatedEvent:
                if let currentUserId = self.currentUserId {
                    if e.cid.type == .messaging, e.member.userId == currentUserId {
                        self.databaseContainer.backgroundReadOnlyContext.perform { [weak self] in
                            guard let self else { return }
                            if let channelDTO = ChannelDTO.load(cid: e.cid, context: self.databaseContainer.backgroundReadOnlyContext),
                               let peer = channelDTO.members.first(where: { $0.user.userId != currentUserId && !$0.user.userId.isEmpty }) {
                                self.databaseContainer.setUserBlocked(e.member.isBlockedFromChannel, userId: peer.user.userId)
                            }
                            self.refreshBlockedUsers()
                        }
                    }
                    if e.eventType == .memberBanned {
                        if e.member.userId == currentUserId {
                            // Q1 = A: Retire active MLS group state while keeping CoreData pre-ban decrypted history.
                            try? self.e2eRepository.deleteGroup(cid: e.cid.rawValue)
                            for topicCid in e.topicCids {
                                try? self.e2eRepository.deleteGroup(cid: topicCid.rawValue)
                            }
                        } else if e.mlsEnabled == true && e.mlsEvicted != true {
                            self.e2eRepository.queuePendingRemoveMembers(userIds: [e.member.userId], in: e.cid)
                        }
                    }
                }
            case let e as FriendRequestEvent:
                DispatchQueue.main.async { [weak self] in
                    NotificationCenter.default.post(name: .ermisFriendRequestsDidChange, object: self)
                    if e.eventType == .friendRequestAccepted {
                        NotificationCenter.default.post(name: .ermisFriendsDidChange, object: self)
                    }
                }
            case is FriendRemovedEvent:
                DispatchQueue.main.async { [weak self] in
                    NotificationCenter.default.post(name: .ermisFriendsDidChange, object: self)
                }
            case let e as UserBlockEvent:
                if let currentUserId = self.currentUserId,
                   !e.blockedId.isEmpty,
                   e.blockerId == currentUserId {
                    self.databaseContainer.setUserBlocked(e.isBlocked, userId: e.blockedId)
                    self.refreshBlockedUsers()
                    if e.isBlocked {
                        DispatchQueue.main.async { [weak self] in
                            NotificationCenter.default.post(name: .ermisFriendsDidChange, object: self)
                            NotificationCenter.default.post(name: .ermisFriendRequestsDidChange, object: self)
                        }
                    }
                }
            case is NotificationInviteCanceledEvent:
                DispatchQueue.main.async { [weak self] in
                    NotificationCenter.default.post(name: .ermisGroupInvitesDidChange, object: self)
                }
            case let e as MemberAddedEvent:
                if e.memberId == self.currentUserId,
                   (e.member == nil || e.member?.memberRole == .pending) {
                    DispatchQueue.main.async { [weak self] in
                        NotificationCenter.default.post(name: .ermisGroupInvitesDidChange, object: self)
                    }
                }
            case let e as MemberRemovedEvent:
                if e.member.userId == self.currentUserId {
                    DispatchQueue.main.async { [weak self] in
                        NotificationCenter.default.post(name: .ermisGroupInvitesDidChange, object: self)
                    }
                }
            case let e as ConnectionStatusUpdated:
                if e.connectionStatus == .connected {
                    self.databaseContainer.configureBlockedUsersPersistence(
                        appGroupIdentifier: self.config.applicationGroupIdentifier,
                        namespace: self.config.effectiveStorageNamespace,
                        userId: self.currentUserId
                    )
                    self.databaseContainer.syncBlockedUsersFromDatabase(currentUserId: self.currentUserId)
                    self.refreshBlockedUsers()
                    if !Bundle.main.isAppExtension {
                        self.consumeNseE2eePlaintextHandoffJournal()
                    }
                }
            default:
                break
            }
        }
        blockedUsersNotificationObserver = NotificationCenter.default.addObserver(
            forName: .ermisBlockedUsersDidChange,
            object: databaseContainer,
            queue: nil
        ) { [weak self] _ in
            self?.clearChannelAttachmentsCaches()
        }
        if let userId = currentUserId, !userId.isEmpty {
            databaseContainer.configureBlockedUsersPersistence(
                appGroupIdentifier: config.applicationGroupIdentifier,
                namespace: config.effectiveStorageNamespace,
                userId: userId,
                recomputePreviews: false
            )
            if !Bundle.main.isAppExtension {
                consumeNseE2eePlaintextHandoffJournal()
            }
        }
        e2eeAttachmentTransferCoordinator?.configureCompletionClient(
            apiClient,
            messageBinding: messageRepository
        )
        e2eeAttachmentTransferCoordinator?.start()

        if let userId = currentUserId, !userId.isEmpty {
            syncStartupTelemetry.beginStartupSession(mode: .warm)
        }
        if config.shouldInitializeMls, let userId = currentUserId {
            do {
                try mlsClient.setup(with: userId)
                authenticationRepository.configureDeviceIdStore(mlsClient.deviceIdStore)
            } catch {
                log.error("Failed to initialize MLS: \(error)")
            }
        }
    }

    deinit {
        if let channelAttachmentsEventObserver {
            eventNotificationCenter.removeObserver(channelAttachmentsEventObserver)
        }
        if let blockedUsersNotificationObserver {
            NotificationCenter.default.removeObserver(blockedUsersNotificationObserver)
        }
        completeConnectionIdWaiters(connectionId: nil)
        completeTokenWaiters(token: nil)
    }

    func setupTokenRefresher() {
        log.info("[AuthRefresh] implementation=single_flight_v2 state=installed", subsystems: .authentication)
        apiClient.tokenRefresher = { [weak repository = authenticationRepository] completion in
            guard let repository else {
                completion(ClientError.MissingTokenProvider())
                return
            }
            repository.refreshToken(completion: completion)
        }
    }

    func setupOfflineRequestQueue() {
        apiClient.queueOfflineRequest = { [weak self] endpoint in
            self?.syncRepository.queueOfflineRequest(endpoint: endpoint)
        }
    }

    func setupConnectionRecoveryHandler(with environment: Environment) {
        guard let webSocketClient = webSocketClient else {
            return
        }

        connectionRecoveryHandler = nil
        let internetConnection = self.internetConnection
            ?? environment.internetConnection(eventNotificationCenter, environment.internetMonitor)
        self.internetConnection = internetConnection
        connectionRecoveryHandler = environment.connectionRecoveryHandlerBuilder(
            webSocketClient,
            eventNotificationCenter,
            extensionLifecycle,
            environment.backgroundTaskSchedulerBuilder(),
            internetConnection,
            config.continueConnectSocketInBackground
        )
    }

    /// Register a custom attachment payload.
    ///
    /// Example:
    /// ```
    /// registerAttachment(CustomAttachmentPayload.self)
    /// ```
    ///
    /// - Parameter payloadType: The payload type of the attachment.
    public func registerAttachment<Payload: AttachmentPayload>(_ payloadType: Payload.Type) {
        Self.attachmentTypesRegistry[Payload.type] = payloadType
    }

    public func updateToken(_ token: Token, userInfo: UserInfo) {
        self.clientId = token.clientId
        self.setRootProjectId(token.projectId)
        self.chainId = token.chainId
        self.setProjecId(token.projectId)
        // First-connection delegates and queued token waiters can start work immediately.
        // Bind the native installation first so HTTP/WS use its canonical device ID.
        if config.shouldInitializeMls {
            do {
                try mlsClient.setup(with: token.userId)
                authenticationRepository.configureDeviceIdStore(mlsClient.deviceIdStore)
            } catch {
                log.error("Failed to initialize MLS: \(error)")
            }
        }
        authenticationRepository.update(token: token, userInfo: userInfo)
        databaseContainer.configureBlockedUsersPersistence(
            appGroupIdentifier: config.applicationGroupIdentifier,
            namespace: config.effectiveStorageNamespace,
            userId: token.userId,
            recomputePreviews: false
        )
    }

    /// Overlaps native OpenMLS provider initialization concurrently with `channel_query`
    /// (`POST /channels`) using structured concurrency (`async let`) to trim non-join cold-login
    /// latency while recording overlapping `CP05_5` `.wasmOrNativeInit` and `.channelQuery` spans (`B08`).
    func prepareStartupOverlappingMlsInitAndChannelQuery(
        userId: String,
        query: ChannelListQuery
    ) async throws -> ChannelListPayload {
        let shouldInitMls = config.shouldInitializeMls
        let mls = self.mlsClient
        let authRepo = self.authenticationRepository
        let api = self.apiClient
        let telemetry = self.syncStartupTelemetry

        return try await BatchExternalJoinCoordinator.overlapProviderInitAndChannelQuery(
            telemetry: telemetry,
            initializeProvider: {
                guard shouldInitMls else { return }
                try await Task.detached(priority: .userInitiated) {
                    try mls.setup(with: userId)
                    authRepo.configureDeviceIdStore(mls.deviceIdStore)
                }.value
            },
            fetchChannelQuery: {
                try await withCheckedThrowingContinuation { continuation in
                    api.requestChannelMetadata(query: query) { result in
                        continuation.resume(with: result)
                    }
                }
            }
        )
    }

    public func setProjecId(_ projectId: String) {
        let changed = self.projectId != projectId
        self.projectId = projectId
        authenticationRepository.projectId = projectId
        if changed {
            databaseContainer.clearBlockedUsers()
            if let currentUserId {
                databaseContainer.configureBlockedUsersPersistence(
                    appGroupIdentifier: config.applicationGroupIdentifier,
                    namespace: config.effectiveStorageNamespace,
                    userId: currentUserId,
                    recomputePreviews: false
                )
                databaseContainer.syncBlockedUsersFromDatabase(currentUserId: currentUserId)
                refreshBlockedUsers()
            }
        }
    }

    public func setRootProjectId(_ rootProjectId: String) {
        self.rootProjectid = rootProjectId
        authenticationRepository.projectId = rootProjectId
    }

    /// Connects the client with the given user.
    ///
    /// - Parameters:
    ///   - userInfo: The user info passed to `connect` endpoint.
    ///   - refreshTokenHelper: The object handle refresh token.
    ///   - completion: The completion that will be called once the **first** user session for the given token is setup.
    ///
    /// - Note: Connect endpoint uses an upsert mechanism. If the user does not exist, it will be created with the given `userInfo`. If user already exists, it will get updated with non-nil fields from the `userInfo`.
    public func connectUser(
        userInfo: UserInfo,
        refreshTokenHelper: ErmisRefreshTokenHelper,
        completion: ((Error?) -> Void)? = nil
    ) {
        let isWarm = (currentUserId == userInfo.id) || mlsClient.hasExistingDatabase(for: userInfo.id)
        telemetryLifecycleLock.lock()
        let continuingPendingLogin = hasPendingLoginAuthSession
        hasPendingLoginAuthSession = false
        hasPreviouslyConnectedInSession = false
        telemetryLifecycleLock.unlock()
        if !continuingPendingLogin {
            syncStartupTelemetry.beginStartupSession(mode: isWarm ? .warm : .cold)
        }
        let connectAuthSpan = syncStartupTelemetry.beginStartupPhase(.auth)

        updateToken(refreshTokenHelper.token, userInfo: userInfo)

        guard let tokenProvider = getTokenProvider(refreshTokenHelper) else {
            connectAuthSpan.end()
            let error = ClientError("Unknow Error")
            completion?(error)
            return
        }

        authenticationRepository.connectUser(
            userInfo: userInfo,
            tokenProvider: tokenProvider,
            completion: { [weak self] error in
                connectAuthSpan.end()
                log.info("mls_auth_checkpoint stage=connect result=\(error == nil ? "accepted" : "rejected")", subsystems: .mls)
                if let error { log.info(ErmisAuthenticationDiagnostics.marker(for: error), subsystems: .mls) }
                if error == nil, let self {
                    self.databaseContainer.configureBlockedUsersPersistence(
                        appGroupIdentifier: self.config.applicationGroupIdentifier,
                        namespace: self.config.effectiveStorageNamespace,
                        userId: self.currentUserId
                    )
                    self.databaseContainer.syncBlockedUsersFromDatabase(currentUserId: self.currentUserId)
                    self.refreshBlockedUsers()
                    if !Bundle.main.isAppExtension {
                        self.consumeNseE2eePlaintextHandoffJournal()
                    }
                }
                completion?(error)
            }
        )
    }

    /// Whether a returning app may display this account's saved chat after an offline connection failure.
    /// This is local read eligibility only: it does not authenticate a session, complete a connection,
    /// or authorize sending. First-login admission remains the host application's responsibility.
    public func canReadCachedSession(afterConnectionFailure error: Error, token: Token) -> Bool {
        func denied(_ reason: StaticString) -> Bool {
            log.info("mls_cached_session_checkpoint result=blocked reason=\(reason)", subsystems: .mls)
            return false
        }
        guard let connectionError = error as? ClientError.ConnectionNotSuccessful else {
            return denied("connection_type")
        }
        guard internetConnection?.status == .unavailable else {
            return denied(internetConnection?.status.isAvailable == true ? "network_available" : "network_unknown")
        }
        guard !token.isExpired else { return denied("token_expired") }
        guard currentUserId == token.userId else { return denied("account") }
        guard projectId == token.projectId else { return denied("project") }
        guard config.isLocalStorageEnabled else { return denied("storage_disabled") }
        guard config.localStorageScope == .user(token.userId) else { return denied("scope") }

        // A server rejection must remain a failure even if the network disappeared afterwards.
        if connectionError.underlyingError != nil, !connectionError.isOffline {
            return denied("connection_other")
        }

        var hasCachedAccount = false
        var reason: StaticString = "cache_missing"
        databaseContainer.viewContext.performAndWait {
            guard databaseContainer.persistentStoreCoordinator.persistentStores.contains(where: {
                // Logical memory storage is also SQLite on supported iOS versions, backed by /dev/null.
                $0.type == NSSQLiteStoreType && $0.url?.isFileURL == true && $0.url?.path != "/dev/null"
            }) else {
                reason = "memory_store"
                return
            }
            guard databaseContainer.viewContext.currentUser != nil else { return }
            reason = "cached_account"
            hasCachedAccount = databaseContainer.viewContext.currentUser?
                .user(of: token.projectId)?.userId == token.userId
        }
        return hasCachedAccount ? true : denied(reason)
    }

    public func register(email: String, password: String, apiKey: String, completion: @escaping ((Result<EmptyResponse, Error>) -> Void)) {
        authenticationRepository.register(email: email,
                                          password: password,
                                          apiKey: apiKey,
                                          completion: completion)
    }

    private func beginLoginAuthSpan() -> StartupPhaseToken {
        telemetryLifecycleLock.lock()
        let shouldStart = !hasPendingLoginAuthSession
        hasPendingLoginAuthSession = true
        telemetryLifecycleLock.unlock()
        if shouldStart {
            syncStartupTelemetry.beginStartupSession(mode: .cold)
        }
        return syncStartupTelemetry.beginStartupPhase(.auth)
    }

    public func login(with email: String, password: String, apiKey: String, completion: @escaping ((Result<AuthenticationPayload, Error>) -> Void)) {
        let authSpan = beginLoginAuthSpan()
        authenticationRepository.login(with: email, password: password, apiKey: apiKey) { result in
            authSpan.end()
            completion(result)
        }
    }

    public func getOtp(with body: GetOtpRequestBody,
                       completion: @escaping ((Result<EmptyResponse, Error>) -> Void)) {
        authenticationRepository.getOTP(body: body,                                        completion: completion)
    }

    public func login(with identifier: String,
                      method: OtpMethod,
                      otp: String,
                      apiKey: String,
                      completion: @escaping ((Result<AuthenticationPayload, Error>) -> Void)) {
        let authSpan = beginLoginAuthSpan()
        authenticationRepository.login(with: .init(identifier: identifier,
                                                   otp: otp,
                                                   method: method,
                                                   apiKey: apiKey)) { result in
            authSpan.end()
            completion(result)
        }
    }

    public func loginFirebasePhone(token: String, apiKey: String,
                                   completion: @escaping (Result<AuthenticationPayload, Error>) -> Void) {
        let authSpan = beginLoginAuthSpan()
        authenticationRepository.loginFirebasePhone(token: token, apiKey: apiKey) { result in
            authSpan.end()
            completion(result)
        }
    }

    public func loginGoogle(with googleIdToken: String,
                      apiKey: String,
                      completion: @escaping ((Result<AuthenticationPayload, Error>) -> Void)) {
        let authSpan = beginLoginAuthSpan()
        authenticationRepository.loginGoogle(with: googleIdToken, apiKey: apiKey) { result in
            authSpan.end()
            completion(result)
        }
    }

    public func loginApple(with token: String,
                           apiKey: String,
                           completion: @escaping ((Result<AuthenticationPayload, Error>) -> Void)) {
        let authSpan = beginLoginAuthSpan()
        authenticationRepository.loginApple(with: token, apiKey: apiKey) { result in
            authSpan.end()
            completion(result)
        }
    }
    /// Disconnects the chat client from the chat servers. No further updates from the servers
    /// are received.
    public func disconnect(completion: @escaping () -> Void) {
        apiClient.clearServerCapabilitiesCache()
        e2eRepository.cancelSyncForSessionBoundary(reason: "disconnect")
        connectionRepository.disconnect(source: .userInitiated) {
            log.info("The `ErmisClient` has been disconnected.", subsystems: .webSocket)
            completion()
        }
        authenticationRepository.clearTokenProvider()
        authenticationRepository.cancelTimers()
        clearChannelAttachmentsCaches()
    }

    /// Disconnects the chat client while preserving the current user's local data.
    public func logout(completion: @escaping () -> Void) {
        logout(localDataPolicy: .preserve, completion: completion)
    }

    /// Disconnects the chat client and applies the requested local-data policy.
    public func logout(
        localDataPolicy: LogoutLocalDataPolicy,
        completion: @escaping () -> Void
    ) {
        telemetryLifecycleLock.lock()
        hasPreviouslyConnectedInSession = false
        hasPendingLoginAuthSession = false
        telemetryLifecycleLock.unlock()
        let transferAccountId = currentUserId
        // Full originals are foreground-only plaintext files. They are never part of the
        // durable upload store, so tear them down independently from account-scoped background
        // transfer cancellation before this client can be reused by another authenticated user.
        Task { [weak self] in
            await self?.e2eeAttachmentOriginalDownloadCoordinator.shutdown()
        }
        do { try e2eRepository.archiveRecovery?.stop() } catch { log.error("archive_recovery stage=logout_clear_failed", subsystems: .mls) }
        e2eRepository.cancelSyncForSessionBoundary(reason: "logout")
        authenticationRepository.logOutUser()
        // Stop tracking active components
        activeChannelControllers.removeAllObjects()
        activeChannelListControllers.removeAllObjects()
        databaseContainer.clearBlockedUsers(clearPersistedSnapshot: true)
        databaseContainer.clearProfileSnapshotVersions()
        apiClient.clearServerCapabilitiesCache()
        clearChannelAttachmentsCaches()
        E2eeAttachmentPreviewCache.shared.clear()
        if case .purgeCurrentUser = localDataPolicy {
            E2eeAttachmentEncryptedPreviewDiskCache.shared.clearAll()
        }

        // Disconnect first so no WebSocket event can enqueue MLS work after runtime teardown.
        disconnect { [weak self] in
            guard let self else {
                DispatchQueue.main.async(execute: completion)
                return
            }
            let finish = {
                log.debug("Logged out user with local data policy \(localDataPolicy).", subsystems: .all)
                DispatchQueue.main.async(execute: completion)
            }
            let applyLocalDataPolicy = {
                switch localDataPolicy {
                case .preserve:
                    self.e2eRepository.reset()
                    finish()
                case .purgeCurrentUser:
                    do {
                        try self.e2eRepository.purgeCurrentUserState()
                    } catch {
                        log.error("Purging current user's MLS state failed with error \(error)", subsystems: .mls)
                    }
                    self.databaseContainer.removeAllData { error in
                        if let error {
                            log.error("Purging current user's local database failed with error \(error)", subsystems: .database)
                        }
                        finish()
                    }
                }
            }
            guard let transferAccountId,
                  let coordinator = self.e2eeAttachmentTransferCoordinator else {
                applyLocalDataPolicy()
                return
            }
            coordinator.cancelTasks(accountId: transferAccountId) { _ in
                applyLocalDataPolicy()
            }
        }
    }

    /// Forward this method from
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    /// The SDK owns the handler exactly once and invokes it only after opaque callback events have
    /// been persisted, drained into the durable transfer store, and reconciled with URLSession.
    @discardableResult
    public func handleE2eeBackgroundURLSessionEvents(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) -> E2eeBackgroundSessionEventHandlingResult {
        guard let coordinator = e2eeAttachmentTransferCoordinator else {
            return .unsupportedSessionIdentifier
        }
        return coordinator.handleEventsForBackgroundURLSession(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }

    public func downloadAttachments(attachments: [AnyMessageAttachment], completion: @escaping([DownloadedAttachment], Error?) -> Void) {
        apiClient.downloadMessageAttachments(attachments, progress: nil, completion: { [weak self] result in
            let downloadedAttachments = result.results.compactMap(\.value)
            let error = result.results.first(where: { $0.error != nil})?.error
            completion(downloadedAttachments, error)
        })
    }

    /// Returns a playable local URL for an E2EE attachment original.
    ///
    /// Standard attachments are returned unchanged. E2EE originals are downloaded only on this
    /// explicit user action, globally hash-verified, frame-decrypted to a protected temporary file,
    /// and then returned to the media viewer. Range streaming is intentionally not used here.
    public func prepareAttachmentForViewing(_ attachment: AnyMessageAttachment) async throws -> URL {
        try await prepareAttachmentForViewing(attachment, progress: { _ in })
    }

    /// Resolves an attachment for an explicit viewer action and reports non-sensitive transfer
    /// progress for that individual original. The byte count is ciphertext received from storage;
    /// callers must keep the UI in a processing state while the phase is verifying/decrypting.
    public func prepareAttachmentForViewing(
        _ attachment: AnyMessageAttachment,
        progress: @escaping @Sendable (E2eeAttachmentOriginalDownloadProgress) -> Void
    ) async throws -> URL {
        try await e2eeAttachmentOriginalDownloadCoordinator.localOriginalURL(
            for: attachment,
            progress: progress
        )
    }

    /// Acquires explicit ownership of a playable attachment original.
    ///
    /// SDK viewers should retain this lease for as long as they read `localURL` and release it on
    /// close, reuse, export completion, or error. Different consumers can safely share the same
    /// verified plaintext without invalidating one another.
    public func acquireAttachmentForViewing(
        _ attachment: AnyMessageAttachment,
        progress: @escaping @Sendable (AttachmentOriginalDownloadProgress) -> Void = { _ in }
    ) async throws -> E2eeAttachmentOriginalLease {
        try await e2eeAttachmentOriginalDownloadCoordinator.localOriginalLease(
            for: attachment,
            progress: progress
        )
    }

    /// Acquires a lease-owned local source suitable for a fresh forwarded upload.
    ///
    /// E2EE opaque originals keep their verified decrypt/download lane. Pending local files are
    /// reused while present. Standard and legacy HTTP(S) attachments are streamed to protected
    /// temporary storage because upload payloads must never be initialized with a remote URL.
    public func acquireAttachmentForForwarding(
        _ attachment: AnyMessageAttachment
    ) async throws -> E2eeAttachmentOriginalLease {
        if let localURL = attachment.uploadingState?.localFileURL,
           localURL.isFileURL,
           FileManager.default.fileExists(atPath: localURL.path) {
            return E2eeAttachmentOriginalLease(localURL: localURL, releaseHandler: {})
        }
        guard let sourceURL = attachment.remoteURL else {
            throw ForwardAttachmentSourceMaterializationError.invalidRemoteURL
        }
        if sourceURL.isFileURL {
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                throw ForwardAttachmentSourceMaterializationError.downloadedFileUnavailable
            }
            return E2eeAttachmentOriginalLease(localURL: sourceURL, releaseHandler: {})
        }
        if E2eeAttachmentOriginalDownloadCoordinator.isOpaqueE2eeAttachment(attachment) {
            return try await acquireAttachmentForViewing(attachment)
        }

        log.info(
            "[ATTACHMENT_FORWARD] stage=source_materialization state=remote_download_started"
        )
        let lease = try await ForwardAttachmentRemoteSourceMaterializer(
            maximumBytes: config.maxAttachmentSize
        ).materialize(
            remoteURL: sourceURL,
            preferredFileExtension: ForwardAttachmentRemoteSourceMaterializer
                .preferredFileExtension(for: attachment)
        )
        log.info(
            "[ATTACHMENT_FORWARD] stage=source_materialization state=remote_download_completed"
        )
        return lease
    }

    /// Streams a standard/legacy HTTP(S) attachment into a lease-owned protected local file.
    /// This is the non-E2EE counterpart of `acquireAttachmentForViewing`: it reports byte
    /// progress but performs no frame-GCM work, and never materializes the whole file as `Data`.
    public func acquireStandardAttachmentForDownload(
        _ attachment: AnyMessageAttachment,
        progress: @escaping @Sendable (E2eeAttachmentOriginalDownloadProgress) -> Void = { _ in }
    ) async throws -> E2eeAttachmentOriginalLease {
        guard !requiresVerifiedE2eeOriginal(attachment),
              let sourceURL = attachment.remoteURL else {
            throw ForwardAttachmentSourceMaterializationError.invalidRemoteURL
        }
        if sourceURL.isFileURL {
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                throw ForwardAttachmentSourceMaterializationError.downloadedFileUnavailable
            }
            return E2eeAttachmentOriginalLease(localURL: sourceURL, releaseHandler: {})
        }

        let expectedBytes = attachment
            .attachment(payloadType: FileAttachmentPayload.self)
            .map { UInt64(clamping: $0.payload.file.size) }
            ?? 0
        log.info("[STANDARD_FILE_DOWNLOAD] state=started")
        let lease = try await ForwardAttachmentRemoteSourceMaterializer(
            maximumBytes: config.maxAttachmentSize
        ).materialize(
            remoteURL: sourceURL,
            preferredFileExtension: ForwardAttachmentRemoteSourceMaterializer
                .preferredFileExtension(for: attachment),
            expectedBytes: expectedBytes,
            progress: progress
        )
        log.info("[STANDARD_FILE_DOWNLOAD] state=completed")
        return lease
    }

    /// Returns an AVAsset-backed playback lease. Every E2EE opaque video uses authenticated
    /// plaintext ranges by default, independently of file size or duration. The verified
    /// local-original lane remains available for explicit rollback, non-E2EE assets, and
    /// transparent fallback when range transport fails.
    public func acquireVideoAttachmentForPlayback(
        _ attachment: AnyMessageAttachment,
        progress: @escaping @Sendable (E2eeAttachmentOriginalDownloadProgress) -> Void = { _ in }
    ) async throws -> E2eeAttachmentPlaybackLease {
        let isOpaqueE2eeVideo = E2eeAttachmentOriginalDownloadCoordinator
            .isOpaqueE2eeAttachment(attachment)
        let usesRangeStreaming = E2eeVideoPlaybackPolicy.usesRangeStreaming(
            isOpaqueE2eeVideo: isOpaqueE2eeVideo,
            clientEnabled: config.isE2eeRangeStreamingEnabled,
            processEnabled: E2eeRangeStreamingFeatureFlag.isEnabled
        )
        guard usesRangeStreaming else {
            if isOpaqueE2eeVideo {
                log.info("[E2EE_VIDEO_PLAYBACK] transport=full_download reason=rollback_disabled")
            } else {
                log.info("[E2EE_VIDEO_PLAYBACK] transport=full_download reason=non_opaque")
            }
            let original = try await acquireAttachmentForViewing(attachment, progress: progress)
            return E2eeAttachmentPlaybackLease(
                asset: AVURLAsset(url: original.localURL),
                releaseHandler: { original.release() }
            )
        }

        log.info("[E2EE_VIDEO_PLAYBACK] transport=range")
        let descriptor = try await e2eeAttachmentOriginalDownloadCoordinator
            .rangeStreamingDescriptor(for: attachment)
        let loader = try E2eeRangeStreamingResourceLoader(
            asset: descriptor.asset,
            grantProvider: { [weak self] assetId in
                guard let self else { throw URLError(.cancelled) }
                let issuedAt = Date()
                guard let cid = try? ChannelId(cid: descriptor.cid) else {
                    throw E2eeAttachmentOriginalDownloadError.invalidOpaqueURL
                }
                let response = try await self.apiClient.e2eeAttachmentDownloadGrant(
                    cid: cid,
                    attachmentId: descriptor.attachmentId,
                    assetId: assetId
                )
                guard let expiresAt = DateFormatter.Ermis.rfc3339Date(from: response.expiresAt) else {
                    throw E2eeAttachmentAPIContractError.invalidExpiry
                }
#if DEBUG
                let debugExpiry = E2eeRangeStreamingDebugGrantExpiry.resolve(
                    serverExpiresAt: expiresAt,
                    issuedAt: issuedAt
                )
                if debugExpiry.wasShortened {
                    log.info("[E2EE_RANGE_PLAYBACK] state=debug_grant_ttl_shortened")
                }
                let effectiveExpiresAt = debugExpiry.expiresAt
#else
                let effectiveExpiresAt = expiresAt
#endif
                return E2eeRangeStreamingGrant(
                    assetId: assetId,
                    grantURL: response.downloadURL,
                    expiresAt: effectiveExpiresAt,
                    issuedAt: issuedAt
                )
            },
            fallbackProvider: { [weak self] in
                guard let self else { throw URLError(.cancelled) }
                return try await self.acquireAttachmentForViewing(attachment, progress: progress)
            },
            attachmentMimeType: attachment.mimetype,
            attachmentFileName: attachment.title
        )
        let asset = loader.makeAsset()
        asset.resourceLoader.setDelegate(
            loader,
            queue: DispatchQueue(label: "network.ermis.e2ee.range-loader")
        )
        return E2eeAttachmentPlaybackLease(asset: asset) {
            loader.invalidate()
        }
    }

    /// Explicitly cancels the durable background GET for one E2EE original.
    ///
    /// Releasing or closing a viewer intentionally does not call this API: it only detaches that
    /// consumer so the transfer can survive navigation and app relaunch. Use this method only for
    /// a user-visible Cancel action. Other attachments and accounts are not affected.
    public func cancelAttachmentOriginalDownload(
        _ attachment: AnyMessageAttachment,
        in cid: ChannelId
    ) async throws {
        guard let accountId = currentUserId,
              let transferCoordinator = e2eeAttachmentTransferCoordinator else {
            throw E2eeAttachmentOriginalDownloadError.backgroundTransferUnavailable
        }
        let reference = try E2eeAttachmentOriginalDownloadCoordinator.opaqueAssetReference(
            for: attachment
        )
        try await withCheckedThrowingContinuation { continuation in
            transferCoordinator.cancelBackgroundDownload(
                accountId: accountId,
                cid: cid.rawValue,
                attachmentId: reference.attachmentId,
                assetId: reference.assetId
            ) { result in
                continuation.resume(with: result)
            }
        }
    }

    /// Returns whether the attachment URL is an opaque E2EE reference that must never be passed
    /// directly to a generic downloader, media library, document picker, or share sheet.
    public func requiresVerifiedE2eeOriginal(_ attachment: AnyMessageAttachment) -> Bool {
        E2eeAttachmentOriginalDownloadCoordinator.isOpaqueE2eeAttachment(attachment)
    }

    /// Backwards-compatible video-specific spelling. Image and video viewers now share the same
    /// authenticated original resolver.
    public func prepareAttachmentForPlayback(_ attachment: AnyMessageAttachment) async throws -> URL {
        try await prepareAttachmentForViewing(attachment)
    }

    /// Returns the readiness of the MLS group effectively used by `cid`.
    public func e2eeReadiness(for cid: ChannelId) -> E2eeChannelReadiness {
        e2eRepository.readiness(for: cid)
    }

    /// Fast, non-blocking check indicating whether the channel currently has an E2EE sync/recovery error.
    public func hasE2eeChannelSyncError(for channel: Channel) -> Bool {
        e2eRepository.hasChannelSyncError(for: channel)
    }

    /// Reads the installed local epoch asynchronously. This does not sync, join, or restore history.
    /// Completion is delivered on the main queue; nil means no readable current local group.
    public func localMlsEpoch(for cid: ChannelId, completion: @escaping (UInt64?) -> Void) {
        let user = currentUserId
        e2eRepository.localGroupEpoch(for: cid) { [weak self] epoch in
            DispatchQueue.main.async {
                completion(self?.currentUserId == user ? epoch : nil)
            }
        }
    }

    /// Prepares the MLS group of a visible channel or topic. Nil means its stored metadata
    /// cannot yet identify an eligible encrypted conversation. Completion runs on main.
    public func prepareForegroundE2eeConversation(
        _ cid: ChannelId, completion: @escaping (E2eeChannelReadiness?) -> Void
    ) {
        let owner = sessionSyncProgress.owner
        e2eRepository.prepareForegroundConversation(cid) { [weak self] state in
            DispatchQueue.main.async {
                guard self?.sessionSyncProgress.owns(owner) == true else { return }
                completion(state)
            }
        }
    }

    /// Replays the last queried history page only when it belongs to this visible timeline.
    public func refreshForegroundE2eeHistory(_ cid: ChannelId) {
        e2eRepository.refreshForegroundHistory(cid)
    }

    /// Runs the Welcome-first bootstrap flow and completes when the channel reaches a terminal state.
    public func ensureE2eeReady(
        for cid: ChannelId,
        completion: @escaping (E2eeChannelReadiness) -> Void
    ) {
        e2eRepository.ensureE2eeReady(for: cid, completion: completion)
    }

    /// Resets the local per-channel External Commit Resync retry budget and triggers an explicit
    /// user-initiated recovery pass for a channel in `.degradedNeedsUserRetry` (`B09`).
    public func retryE2eeChannelResync(
        for cid: ChannelId,
        completion: @escaping (E2eeChannelReadiness) -> Void
    ) {
        e2eRepository.retryExternalCommitResync(for: cid, completion: completion)
    }

    /// Resets the local per-channel External Commit Resync retry budget without immediately
    /// triggering network sync (`B09`). Respects active server `Retry-After` cooldown unless
    /// `clearCooldown` is explicitly `true`.
    @discardableResult
    public func resetE2eeChannelResyncBudget(for cid: ChannelId, clearCooldown: Bool = false) -> Bool {
        e2eRepository.resetExternalCommitResyncBudget(for: cid, clearCooldown: clearCooldown)
    }

    func createBackgroundWorkers() {
        guard config.isClientInActiveMode else { return }

        // All production workers
        backgroundWorkers = [
            MessageSender(
                messageRepository: messageRepository,
                eventsNotificationCenter: eventNotificationCenter,
                database: databaseContainer,
                apiClient: apiClient,
                internetConnection: internetConnection
            ),
            NewUserQueryUpdater(database: databaseContainer, apiClient: apiClient),
            MessageEditor(messageRepository: messageRepository, e2eRepository: e2eRepository, database: databaseContainer, apiClient: apiClient),
            AttachmentQueueUploader(
                database: databaseContainer,
                apiClient: apiClient,
                attachmentPostProcessor: config.uploadedAttachmentPostProcessor,
                attachmentStorageBaseURL: config.localAttachmentsStorageFolderURL,
                e2eePreparationCoordinator: e2eeAttachmentTransferCoordinator.map {
                    E2eeAttachmentPreparationCoordinator(
                        transferCoordinator: $0,
                        initializingClient: apiClient,
                        maxAttachmentsPerMessage: config.maxAttachmentsPerMessage
                    )
                },
                currentUserId: { [weak self] in self?.currentUserId }
            )
        ]
    }

    /// Refreshes cross-process Core Data observers so pending messages and attachments staged
    /// by the Share Extension into the shared App Group container start uploading immediately.
    public func resumePendingSharedUploads() {
        guard config.isClientInActiveMode else { return }
        databaseContainer.viewContext.perform { [weak self] in
            self?.databaseContainer.viewContext.refreshAllObjects()
        }
        for worker in backgroundWorkers {
            if let uploader = worker as? AttachmentQueueUploader {
                uploader.refreshCrossProcessPendingUploads()
            } else if let sender = worker as? MessageSender {
                sender.refreshCrossProcessPendingMessages()
            }
        }
    }

    func trackChannelController(_ channelController: ChannelController) {
        activeChannelControllers.add(channelController)
    }

    func trackChannelListController(_ channelListController: ChannelListController) {
        activeChannelListControllers.add(channelListController)
    }

    func completeConnectionIdWaiters(connectionId: String?) {
        connectionRepository.completeConnectionIdWaiters(connectionId: connectionId)
    }

    func completeTokenWaiters(token: Token?) {
        authenticationRepository.completeTokenWaiters(token: token)
    }

    /// Sets the user token to the client, this method is only needed to perform API calls
    /// without connecting as a user.
    /// You should only use this in special cases like a notification service or other background process
    public func setToken(token: Token) {
        authenticationRepository.setToken(token: token, completeTokenWaiters: true)
    }

    public func subscribe() {
        syncRepository.subscribe()
    }

    public func syncStickers() {
        syncRepository.syncStickers()
    }

    /// Fetch all users infomation
    ///  - Parameters completion: A block to be executed when the process is completed. Contains an error if something went wrong

    public func fetchUsers(completion: @escaping (Error?) -> Void) {
        apiClient.request(endpoint: .users(query: .search(term: "", projectId: projectId))) { [weak self] result in
            switch result {
            case .success(let userListPayload):
                self?.databaseContainer.write { [weak self] session in
                    session.saveUsers(payload: userListPayload,
                                      projectId: self?.projectId ?? "",
                                      query: .search(term: "",
                                                     projectId: self?.projectId ?? ""))
                }
                completion(nil)
            case .failure(let error):
                completion(error)
            }
        }
    }

    /// Fetch user infomation from ids list.
    ///
    /// - Parameters:
    ///   - ids: The list of userId of user.
    ///   - projectId: The current projectId.
    ///   - completion: A block to be executed when the process is completed. Contains Result of `ChatUser` list or `Error`
    public func fetchUsers(with ids: [String],
                           completion: @escaping (Result<[ChatUser], Error>) -> Void) {
        let owner = apiClient.captureSessionNetworkOwner()
        let projectId = self.projectId, database = databaseContainer
        let requestId = UUID().uuidString.lowercased(), started = ProcessInfo.processInfo.systemUptime
        func trace(_ stage: String, count: Int) {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            log.info("user_profile_load stage=\(stage) request_id=\(requestId) count=\(count) elapsed_ms=\(elapsed)", subsystems: .mls)
        }
        trace("query_started", count: ids.count)
        apiClient.request(endpoint: .users(with: ids, projectId: projectId)) { result in
            do { try owner() } catch {
                trace("retired", count: 0); completion(.failure(error)); return
            }
            switch result {
            case .success(let userListPayload):
                trace("query_received", count: userListPayload.users.count)
                var models: [ChatUser] = []
                database.write { session in
                    try owner()
                    let users = session.saveUsers(payload: userListPayload,
                                                  projectId: projectId,
                                                  query: nil)
                    models = users.compactMap { try? $0.asModel() }
                } completion: { error in
                    if let error {
                        trace("store_failed", count: 0); completion(.failure(error)); return
                    }
                    do { try owner() } catch {
                        trace("retired", count: 0); completion(.failure(error)); return
                    }
                    trace("store_finished", count: models.count)
                    completion(.success(models))
                }
            case .failure(let error):
                trace("query_failed", count: 0)
                completion(.failure(error))
            }
        }
    }

    /// Renews the connected session using its installed token provider. The same
    /// single-flight and credential validation used for an expired-token response apply.
    /// This does not log out the user or reset local MLS state.
    public func refreshAuthentication(completion: @escaping (Error?) -> Void) {
        guard currentUserId != nil else {
            completion(ClientError.MissingTokenProvider())
            return
        }
        authenticationRepository.refreshToken(completion: completion)
    }

    public func ermisRefreshToken(_ token: Token, refreshToken: String, completion: @escaping ((Result<AuthenticationPayload, Error>) -> Void)) {
        apiClient.refreshTokenRequest(endpoint: .refreshToken(token, refresToken: refreshToken), completion: completion)
    }

    /// Fetch channel attachment of given `ChannelAttachmentFilterType`.
    ///
    /// - Parameters:
    ///   - cid: The id of channel.
    ///   - attachmentTypes: The list of `ChannelAttachmentFilterType` to filter.
    ///   - completion: A block to be executed when the process is completed.
    ///   Contains Result of `ChannelAttachmentListPayload` list or `Error`
    public func getAttachments(in cid: ChannelId,
                               attachmentTypes: [ChannelAttachmentType],
                               forceRefresh: Bool = false,
                               completion: @escaping (Result<[ChannelAttachmentPayload], Error>) -> Void) {
        let typeKey = attachmentTypes.map(\.rawValue).sorted().joined(separator: ",")
        let cacheKey = "\(cid.rawValue)|\(typeKey)"
        if !forceRefresh {
            let cached: [ChannelAttachmentPayload]? = channelAttachmentsCacheLock.withLock {
                guard let entry = standardChannelAttachmentsCache[cacheKey],
                      Date().timeIntervalSince(entry.fetchedAt) < Self.channelAttachmentsCacheTTL else {
                    return nil
                }
                return entry.items
            }
            if let cached {
                let blockedUserIds = self.blockedUserIds
                let currentUserId = self.currentUserId
                let visibleCached = cached.filter { item in
                    !BlockedUserFilter.isHiddenBlockedGroupMessage(
                        cid: cid.rawValue,
                        senderId: item.userId,
                        typeRaw: nil,
                        blockedUserIds: blockedUserIds,
                        currentUserId: currentUserId
                    )
                }
                completion(.success(visibleCached))
                return
            }
        }
        apiClient.request(endpoint: .channelAttachment(cid: cid,
                                                       body: .init(attachmentTypes: attachmentTypes)),
                          completion: { [weak self] result in
            guard let self else {
                completion(.failure(ClientError.ClientHasBeenDeallocated()))
                return
            }
            switch result {
            case .success(let channelAttachmentList):
                // Batch-resolve unique sender user models once on the background read context
                // instead of blocking `viewContext` (main thread) once per attachment.
                let uniqueUserIds = Set(channelAttachmentList.attachments.map(\.userId))
                let projectId = self.projectId
                let readContext = self.databaseContainer.backgroundReadOnlyContext
                readContext.perform {
                    var usersById: [String: ChatUser] = [:]
                    usersById.reserveCapacity(uniqueUserIds.count)
                    for userId in uniqueUserIds {
                        if let dto = readContext.user(id: userId, projectId: projectId),
                           let user = try? dto.asModel() {
                            usersById[userId] = user
                        }
                    }
                    let channelAttachments = channelAttachmentList.attachments.map { item -> ChannelAttachmentPayload in
                        var updated = item
                        updated.user = usersById[item.userId]
                        return updated
                    }
                    self.channelAttachmentsCacheLock.withLock {
                        self.standardChannelAttachmentsCache[cacheKey] = (fetchedAt: Date(), items: channelAttachments)
                    }
                    let blockedUserIds = self.blockedUserIds
                    let currentUserId = self.currentUserId
                    let visibleAttachments = channelAttachments.filter { item in
                        !BlockedUserFilter.isHiddenBlockedGroupMessage(
                            cid: cid.rawValue,
                            senderId: item.userId,
                            typeRaw: nil,
                            blockedUserIds: blockedUserIds,
                            currentUserId: currentUserId
                        )
                    }
                    completion(.success(visibleAttachments))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        })
    }

    /// Thread-safe global blocked-users store hydrated via PA2 `GET /v1/blocks` (with legacy fallback).
    public var blockedUsersStore: BlockedUsersStore {
        databaseContainer.blockedUserStore
    }

    /// Returns the set of user IDs currently blocked by the active user (direction-aware).
    public var blockedUserIds: Set<UserId> {
        databaseContainer.blockedUserStore.blockedUserIds
    }

    /// Returns `true` when `userId` is currently blocked by the active user.
    public func isUserBlocked(_ userId: String?) -> Bool {
        databaseContainer.blockedUserStore.isBlocked(userId)
    }

    /// Refreshes the blocked user ID set from PA2 `GET /v1/blocks` (falling back to legacy
    /// `/contacts/list` when talking to an older backend) and updates cached group previews & observers.
    /// PA4 Phase 4B: Consumes any plaintext handoff entries written by the iOS NSE Lite Reader
    /// into Core Data `MessageDecryptDTO` so already-decrypted push notifications never show
    /// "Encrypted message unavailable" when the user opens the channel.
    public func consumeNseE2eePlaintextHandoffJournal(completion: (() -> Void)? = nil) {
        guard let userId = currentUserId, !userId.isEmpty,
              let storageRoot = config.mlsStorageFolderURL else {
            completion?()
            return
        }
        let journal = NseE2eePlaintextHandoffJournal(storageRootURL: storageRoot, userId: userId)
        let entries = journal.consumeAll()
        guard !entries.isEmpty else {
            completion?()
            return
        }
        databaseContainer.write { session in
            for entry in entries {
                _ = try? session.saveMessageDecrypt(
                    payload: entry.payload,
                    messageId: entry.messageId,
                    ciphertextHash: entry.ciphertextSha256Data
                )
            }
        } completion: { _ in
            completion?()
        }
    }

    public func refreshBlockedUsers(completion: ((Set<UserId>) -> Void)? = nil) {
        guard let currentUserId = currentUserId, !currentUserId.isEmpty else {
            completion?([])
            return
        }
        let activeProjectId = projectId
        apiClient.request(endpoint: .getBlockedUsers(projectId: activeProjectId)) { [weak self] result in
            guard let self else {
                completion?([])
                return
            }
            guard self.currentUserId == currentUserId else {
                completion?(self.blockedUserIds)
                return
            }
            switch result {
            case let .success(payload):
                let blocked = Set(payload.blocks.map(\.blockedId).filter { !$0.isEmpty && $0 != currentUserId })
                self.databaseContainer.updateBlockedUserIds(blocked, authoritative: true)
                completion?(blocked)
            case .failure:
                // Graceful fallback for older backends without PA2 `/v1/blocks`.
                self.apiClient.request(endpoint: .getFriendContacts(projectId: activeProjectId)) { [weak self] legacyResult in
                    guard let self else {
                        completion?([])
                        return
                    }
                    guard self.currentUserId == currentUserId else {
                        completion?(self.blockedUserIds)
                        return
                    }
                    switch legacyResult {
                    case let .success(payload):
                        let contacts = payload.projectUserIds[activeProjectId]
                            ?? payload.projectUserIds.values.flatMap { $0 }
                        let blocked = BlockedUserFilter.extractBlockedUserIds(
                            from: contacts,
                            currentUserId: currentUserId
                        )
                        self.databaseContainer.updateBlockedUserIds(blocked, authoritative: true)
                        completion?(blocked)
                    case .failure:
                        completion?(self.blockedUserIds)
                    }
                }
            }
        }
    }

    /// Loads link preview items for Channel Info's Links tab across Standard, E2EE, and
    /// upgraded Standard→E2EE channels.
    ///
    /// - E2EE messages keep text and links encrypted on Bellboy, so `POST /e2ee_attachments/query`
    ///   never returns links. We extract link previews and text URLs from locally decrypted
    ///   Core Data messages on `backgroundReadOnlyContext`, and merge any server-indexed
    ///   Standard `linkPreview` rows when the channel is Standard or has pre-E2EE history.
    public func getLinkAttachments(
        in cid: ChannelId,
        isE2eeEnabled: Bool,
        limit: Int = 500,
        forceRefresh: Bool = false,
        completion: @escaping (Result<[ChannelAttachmentPayload], Error>) -> Void
    ) {
        let readContext = databaseContainer.backgroundReadOnlyContext
        readContext.perform { [weak self] in
            guard let self else {
                completion(.failure(ClientError.ClientHasBeenDeallocated()))
                return
            }

            let channelDTO = readContext.channel(cid: cid)
            let hasPreE2eeHistory = channelDTO?.mlsEnabledAt != nil

            let request = NSFetchRequest<MessageDTO>(entityName: MessageDTO.entityName)
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "cid == %@", cid.rawValue),
                NSPredicate(format: "deletedAt == nil"),
                NSPredicate(format: "isHardDeleted == NO"),
                NSPredicate(format: "type != %@", "deleted")
            ])
            request.sortDescriptors = [NSSortDescriptor(keyPath: \MessageDTO.createdAt, ascending: false)]
            request.fetchLimit = max(1, limit)

            let detector = TextLinkDetector()
            let blockedUserIds = readContext.blockedUserIds
            let currentUserId = self.currentUserId
            var localLinks: [ChannelAttachmentPayload] = []
            if let messageDTOs = try? readContext.fetch(request) {
                for dto in messageDTOs {
                    if BlockedUserFilter.isHiddenBlockedGroupMessage(
                        cid: cid.rawValue,
                        senderId: dto.user.userId,
                        typeRaw: dto.type,
                        blockedUserIds: blockedUserIds,
                        currentUserId: currentUserId
                    ) {
                        continue
                    }
                    guard let message = try? dto.asModel() else { continue }
                    let linkAttachments = message.linkAttachments
                    let extracted = ChannelLinkAttachmentExtractor.extractFromMessage(
                        messageId: message.id,
                        cid: cid,
                        userId: message.author.id,
                        user: message.author,
                        createdAt: message.createdAt,
                        updatedAt: message.updatedAt,
                        text: message.text,
                        linkAttachments: linkAttachments,
                        detector: detector
                    )
                    if !extracted.isEmpty {
                        localLinks.append(contentsOf: extracted)
                    }
                }
            }

            let shouldFetchServerLinks = !isE2eeEnabled || hasPreE2eeHistory
            guard shouldFetchServerLinks else {
                let merged = ChannelLinkAttachmentExtractor.mergeAndSort(
                    serverItems: [],
                    localItems: localLinks
                )
                completion(.success(merged))
                return
            }

            self.getAttachments(
                in: cid,
                attachmentTypes: [.linkPreview],
                forceRefresh: forceRefresh
            ) { result in
                switch result {
                case let .success(serverItems):
                    let filteredServerItems = serverItems.filter { item in
                        !BlockedUserFilter.isHiddenBlockedGroupMessage(
                            cid: cid.rawValue,
                            senderId: item.userId,
                            typeRaw: nil,
                            blockedUserIds: blockedUserIds,
                            currentUserId: currentUserId
                        )
                    }
                    let merged = ChannelLinkAttachmentExtractor.mergeAndSort(
                        serverItems: filteredServerItems,
                        localItems: localLinks
                    )
                    completion(.success(merged))
                case let .failure(error):
                    if !localLinks.isEmpty || isE2eeEnabled {
                        let merged = ChannelLinkAttachmentExtractor.mergeAndSort(
                            serverItems: [],
                            localItems: localLinks
                        )
                        completion(.success(merged))
                    } else {
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    func getTokenProvider(_ refreshTokenHelper: ErmisRefreshTokenHelper) -> TokenProvider? {
        { [weak self] completion in
            guard let self else {
                completion(.failure(ClientError.ClientHasBeenDeallocated()))
                return
            }
            if let initialToken = refreshTokenHelper.consumeInitialTokenIfValid() {
                log.info("mls_auth_checkpoint stage=initial_token result=accepted", subsystems: .mls)
                completion(.success(initialToken))
                return
            }

            log.info("mls_auth_checkpoint stage=refresh_token result=started", subsystems: .mls)
            refreshTokenHelper.loadRefreshedToken(request: { previous, refresh, callback in
                self.ermisRefreshToken(previous, refreshToken: refresh, completion: callback)
            }) { result in
                switch result {
                case .success(let token):
                    log.info("mls_auth_checkpoint stage=refresh_token result=accepted", subsystems: .mls)
                    completion(.success(token))
                case .failure(let error):
                    log.info("mls_auth_checkpoint stage=refresh_token result=rejected", subsystems: .mls)
                    log.info(ErmisAuthenticationDiagnostics.marker(for: error), subsystems: .mls)
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: - Signal
    public func sendSignal(body: CallSignalRequestBody) async throws -> CallSignalRequestPayload {
        try await callRepository.sendSignal(body: body)
    }

    // TODO: - Break wallet to another target
    // MARK: - Wallet

    // create challange message to sign wallet.
    public func startAuth(with address: String) async throws -> SignWalletPayload {
        try await walletRepository.startAuth(with: address)
    }

    // Get token
    public func walletAuthenticate(with signature: String,
                                   address: String,
                                   nonce: String) async throws -> AuthenticationPayload {
        let authenticationPayload = try await walletRepository.walletAuthenticate(with: signature,
                                                                                  address: address,
                                                                                  nonce: nonce)
        if let token = try? Token(rawValue: authenticationPayload.token) {
            self.projectId = token.projectId
            self.clientId = token.clientId
            self.chainId = token.chainId
        }
        return authenticationPayload
    }

    public func getChains() async throws -> ChainListPayload {
        try await walletRepository.getChains()
    }

    public func getChains(completion: @escaping (Result<ChainListPayload, Error>) -> Void) {
        walletRepository.getChains(completion: completion)
    }

    public func getClients(on chain: String) async throws -> [ErmisClientPayload] {
        try await walletRepository.getClients(on: chain)
    }

    public func getProjects(of client: String, on chain: String) async throws -> [ErmisProjectPayload] {
        try await walletRepository.getProjects(of: client, on: chain)
    }

    public func joinProject(_ projectId: String, completion: @escaping (Result<ChainListPayload, Error>) -> Void) {
        walletRepository.joinProject(projectId, completion: completion)
    }

    public func getDeleteUserChallange() async throws -> SignWalletPayload {
        try await apiClient.request(endpoint: .getDeleteUserChallange())
    }

    public func deleteUser(signature: String) async throws {
        try await apiClient.request(endpoint: .deleteUser(signature: signature))
    }

    public func deleteUserFirebase(token: String, apiKey: String,
                                   completion: @escaping (Result<EmptyResponse, Error>) -> Void) {
        apiClient.request(endpoint: .deleteUserFirebase(token: token, apiKey: apiKey), completion: completion)
    }

    public func getDeleteUserOtp(completion: @escaping ((Result<EmptyResponse, Error>) -> Void)) {
        apiClient.request(endpoint: .getDeleteUserOtp(), completion: completion)
    }

    public func deleteUser(identifier: String,
                           otp: String,
                           method: OtpMethod,
                           apikey: String,
                           completion: @escaping ((Result<EmptyResponse, Error>) -> Void)) {
        apiClient.request(endpoint: .deleteUser(body: .init(identifier: identifier, otp: otp, method: method, apiKey: apikey)), completion: completion)
    }

    public func getUnreadChannelList(channelListQuery: ChannelListQuery,
                                     completion: @escaping (Result<UnreadProjectListPayload, Error>) -> Void) {
        apiClient.request(endpoint: .channels(query: channelListQuery), completion: { [weak self] result in
            switch result {
            case .success(let channeListPayload):
                let unreadProjectList = UnreadProjectListPayload(projects: [])
                for channel in channeListPayload.channels {
                    let projectId = channel.channel.cid.projectId
                    if !unreadProjectList.projects.contains(where: { $0.projectId == projectId }) {
                        unreadProjectList.projects.append(UnreadProjectPayload(projectId: projectId,
                                                                               unreadCount: 0))
                    }
                    if let index = unreadProjectList.projects
                        .firstIndex(where: { $0.projectId == projectId }) {
                        unreadProjectList.projects[index].unreadCount =
                        channel.channelReads
                            .filter { $0.user.userId == self?.currentUserId }
                            .reduce(into: unreadProjectList.projects[index].unreadCount, { partialResult, channelRead in
                                partialResult += channelRead.unreadMessagesCount
                            })
                    }
                }
                completion(.success(unreadProjectList))
            case .failure(let error):
                completion(.failure(error))
            }
        })
    }

    public func getUser(with id: String) -> ChatUser? {
        var result: ChatUser?
        databaseContainer.viewContext.performAndWait {
            let userDTO = databaseContainer.viewContext.user(id: id, projectId: projectId)
            result = try? userDTO?.asModel()
        }
        return result
    }
    // MARK: - Server Capabilities & Client Version Update Policy

    /// Returns the most recently cached server capabilities payload, if discovered in this session.
    public var cachedServerCapabilities: ServerCapabilitiesPayload? {
        apiClient.cachedServerCapabilities
    }

    /// Most recently evaluated client update policy from `GET /v1/capabilities` or `HTTP 426`.
    public var currentClientUpdatePolicy: ClientUpdatePolicy? {
        apiClient.currentClientUpdatePolicy
    }

    /// Combine publisher emitting typed client update policy transitions without presenting any SDK UI.
    public var clientUpdatePolicyPublisher: AnyPublisher<ClientUpdatePolicy?, Never> {
        apiClient.clientUpdatePolicyPublisher
    }

    /// Convenience callback for non-Combine host apps invoked whenever the evaluated `ClientUpdatePolicy` changes.
    public var onClientUpdatePolicyChanged: ((ClientUpdatePolicy?) -> Void)? {
        get { apiClient.onClientUpdatePolicyChanged }
        set { apiClient.onClientUpdatePolicyChanged = newValue }
    }

    /// Registers an additional observer closure for `ClientUpdatePolicy` updates and returns a cancellable token.
    ///
    /// - Parameters:
    ///   - deliverCurrent: When `true` and a non-nil policy is already known, invokes `handler` immediately.
    ///   - handler: Closure called whenever the evaluated policy changes.
    @discardableResult
    public func addClientUpdatePolicyObserver(
        deliverCurrent: Bool = true,
        _ handler: @escaping (ClientUpdatePolicy?) -> Void
    ) -> ClientUpdatePolicyObservationToken {
        apiClient.addClientUpdatePolicyObserver(deliverCurrent: deliverCurrent, handler)
    }

    /// Fetches (or returns cached) public server capabilities from `GET /v1/capabilities`.
    /// Defaults conservatively to `.fallback` (all feature flags `false`) on 404, missing fields, or errors.
    public func fetchServerCapabilities(
        forceRefresh: Bool = false,
        completion: @escaping (ServerCapabilitiesPayload) -> Void
    ) {
        apiClient.fetchServerCapabilities(forceRefresh: forceRefresh) { capabilities in
            DispatchQueue.main.async {
                completion(capabilities)
            }
        }
    }

    // MARK: - Invite
    public func acceptInvite(cid: ChannelId, completion: @escaping ((Error?) -> Void)) {
        let acceptToken = e2eRepository.beginLocalInviteAccept(in: cid)
        apiClient.request(endpoint: .acceptInvite(cid: cid)) { [weak self] (result: Result<AcceptInviteResponseBody, Error>) in
            guard let self else {
                completion(result.error)
                return
            }
            switch result {
            case .failure(let error):
                self.e2eRepository.cancelLocalInviteAccept(in: cid, token: acceptToken)
                completion(error)
            case .success(let response):
                self.e2eRepository.completeAcceptInvite(
                    cid: cid,
                    response: response,
                    acceptToken: acceptToken,
                    completion: completion
                )
            }
        }
    }

    public func skipInvite(cid: ChannelId, completion: @escaping ((Error?) -> Void)) {
        apiClient.request(endpoint: .skipInvite(cid: cid)) { result in
            completion(result.error)
        }
    }

    public func rejectInvite(cid: ChannelId, completion: @escaping ((Error?) -> Void)) {
        let rejectContext = e2eRepository.beginLocalInviteReject(in: cid)
        apiClient.request(endpoint: .rejectInvite(cid: cid)) { [weak self] result in
            guard let self else {
                completion(result.error)
                return
            }
            if result.error == nil {
                self.e2eRepository.completeLocalInviteReject(in: cid, context: rejectContext)
                for controller in self.activeChannelControllers.allObjects where controller.cid == cid {
                    controller.revokeLocalMembershipAccess()
                }
                for listController in self.activeChannelListControllers.allObjects {
                    listController.handleLocalInviteRejected(cid: cid)
                }
            }
            completion(result.error)
        }
    }
    // MARK: - E2E
    // MARK: - Call
    @discardableResult
    package
    func sendSignal(for callId: String?,
                    sessionId: String?,
                    cid: ChannelId,
                    action: CallAction,
                    isVideo: Bool,
                    sdp: String? = nil,
                    metadata: Metadata?) async throws -> CallSignalRequestPayload {
        let body = CallSignalRequestBody(sessionId: sessionId ?? "",
                                         callId: callId,
                                         cid: cid,
                                         action: action,
                                         isVideo: isVideo,
                                         metadata: metadata)
        return try await self.callRepository.sendSignal(body: body)
    }

    /// Queries Bellboy directly over HTTP (without requiring a WebSocket `connection_id` or
    /// touching Core Data observers) to check the authoritative current state of a call's
    /// signal message (`audioCallStart`/`videoCallStart` vs terminal ended/missed/rejected).
    public func fetchSignalMessage(cid: ChannelId, callId: MessageId) async throws -> SignalMessage? {
        let query = ChannelQuery(cid: cid, pageSize: 10)
        return try await withCheckedThrowingContinuation { continuation in
            apiClient.request(endpoint: .queryChannelWithoutConnectionId(query: query)) { result in
                switch result {
                case .success(let payload):
                    if let message = payload.messages.first(where: { $0.id == callId }),
                       message.type == .signal {
                        continuation.resume(returning: SignalMessage(signalMessage: message.text))
                    } else {
                        continuation.resume(returning: nil)
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func handelPushKitPayload(_ payload: [AnyHashable: Any]) throws -> CallSignalEvent {
        guard let dataPayload = payload["data"] as? String,
              let data = try? dataPayload.data(using: .utf8),
              let callSignalEventDTO = try? EventDecoder().decode(from: data) as? CallSignalEventDTO else {
            throw ClientError.Unexpected("Precondition failed")
        }

        // backgroundReadOnlyContext is a private-queue context. All Core Data
        // access must happen on its queue via performAndWait to avoid crashes.
//        var channel: Channel?
//        databaseContainer.viewContext.performAndWait {
//            channel = try? databaseContainer.backgroundReadOnlyContext.channel(cid: callSignalEventDTO.cid)?.asModel()
//        }

        guard let channel = try? databaseContainer.viewContext.channel(cid: callSignalEventDTO.cid)?.asModel() else {
            throw ClientError.ChannelDoesNotExist(cid: callSignalEventDTO.cid)
        }

        let callSignalEvent = CallSignalEvent(userId: callSignalEventDTO.userId,
                                              sessionId: callSignalEventDTO.sessionId,
                                              callId: callSignalEventDTO.callId,
                                              channel: channel,
                                              callAction: callSignalEventDTO.callAction,
                                              isVideo: callSignalEventDTO.isVideo,
                                              createdAt: callSignalEventDTO.createdAt,
                                              metadata: callSignalEventDTO.metadata)
        return callSignalEvent
    }
}

extension ErmisClient: AuthenticationRepositoryDelegate {
    func logOutUser(completion: @escaping () -> Void) {
        logout(completion: completion)
    }

    func didFinishSettingUpAuthenticationEnvironment(for state: EnvironmentState) {
        _ = archiveRecovery
        switch state {
        case .firstConnection, .newUser:
            if case .newUser = state {
                e2eRepository.cancelSyncForSessionBoundary(reason: "account_switch")
            }
            e2eRepository.loginTime = Date()
            createBackgroundWorkers()
        case .newToken:
            // After reinstall UserDefaults is cleared but Keychain token persists,
            // so the state is .newToken with a nil loginTime. Restore it here.
            if e2eRepository.loginTime == nil {
                e2eRepository.loginTime = Date()
            }
            if backgroundWorkers.isEmpty {
                createBackgroundWorkers()
            }
        }
    }
}

extension ErmisClient: ConnectionStateDelegate {
    func webSocketClient(_ client: WebSocketClient, didUpdateConnectionState state: WebSocketConnectionState) {
        switch state {
        case .connecting:
            telemetryLifecycleLock.lock()
            let isReconnect = hasPreviouslyConnectedInSession
            telemetryLifecycleLock.unlock()
            if isReconnect {
                syncStartupTelemetry.beginStartupSession(mode: .reconnect)
            }
        case .connected:
            telemetryLifecycleLock.lock()
            let wasPreviouslyConnected = hasPreviouslyConnectedInSession
            hasPreviouslyConnectedInSession = true
            telemetryLifecycleLock.unlock()
            if wasPreviouslyConnected, syncStartupTelemetry.currentSessionMode != .reconnect {
                syncStartupTelemetry.beginStartupSession(mode: .reconnect)
            }
        case .disconnected(let source):
            if let wsError = source.serverError?.underlyingError as? WebSocketEngineError,
               wsError.code == 4003 {
                e2eRepository.cancelSyncForSessionBoundary(reason: "ws_4003_unauthorized")
            }
        case .initialized, .waitingForConnectionId, .disconnecting:
            break
        }
        connectionRepository.handleConnectionUpdate(
            state: state,
            onExpiredToken: { [weak repository = authenticationRepository, weak client] in
                let account = repository?.currentUserId
                repository?.refreshToken { [weak repository, weak client] error in
                    guard let error, repository?.currentUserId == account,
                          !(error is ClientError.MissingRefreshToken), !(error is ClientError.RefreshTokenExpired),
                          !(error is ClientError.MissingTokenProvider) else { return }
                    client?.resumeAfterTransientTokenRefreshFailure(error)
                }
            }
        )
        connectionRecoveryHandler?.webSocketClient(client, didUpdateConnectionState: state)
    }
}

/// `Client` provides connection infomations for the `RequestEncoder`s it creates.
extension ErmisClient: ConnectionProviderDelegate {
    func provideToken(timeout: TimeInterval = 10, completion: @escaping (Result<Token, Error>) -> Void) {
        authenticationRepository.provideToken(timeout: timeout, completion: completion)
    }

    func provideConnectionId(timeout: TimeInterval = 10, completion: @escaping (Result<ConnectionId, Error>) -> Void) {
        connectionRepository.provideConnectionId(timeout: timeout, completion: completion)
    }
}

extension ClientError {
    public class MissingLocalStorageURL: ClientError {
        override public var localizedDescription: String { "The URL provided in ErmisClientConfig is `nil`." }
    }

    public class ConnectionNotSuccessful: ClientError {
        /// True only for recognized offline transport causes, including the SDK's socket/engine wrappers.
        /// A timeout, absent cause or server/authentication rejection is not an offline cause.
        public var isOffline: Bool {
            let cause: Error?
            if let socketError = underlyingError as? ClientError.WebSocket {
                cause = socketError.underlyingError
            } else {
                cause = underlyingError
            }
            return cause?.isInternetOfflineError == true
        }

        override public var localizedDescription: String {
            """
            Connection to the API has failed.
            \n
            API Error: \(String(describing: errorDescription))
            """
        }
    }

    public class MissingToken: ClientError {}
    class WaiterTimeout: ClientError {}

    public class ClientIsNotInActiveMode: ClientError {
        override public var localizedDescription: String {
            """
                ErmisClient is in connectionless mode, it cannot connect to websocket.
                Please check `ErmisClientConfig.isClientInActiveMode` for additional info.
            """
        }
    }

    public class ConnectionWasNotInitiated: ClientError {
        override public var localizedDescription: String {
            """
                Before performing any other actions on chat client it's required to connect by using \
                one of the available `connect` methods e.g. `connectUser`.
            """
        }
    }
    
    public class ClientHasBeenDeallocated: ClientError {
        override public var localizedDescription: String {
            "ErmisClient has been deallocated, make sure to keep at least one strong reference to it."
        }
    }

    public class MissingTokenProvider: ClientError {
        override public var localizedDescription: String {
            """
                Missing token refresh provider to get a new token
                When using expiring tokens you need to provide a way to refresh it by passing `tokenProvider` when \
                calling `ErmisClient.connectUser()`.
            """
        }
    }

    public final class AddMembersAlreadyInvitedOrExisting: ClientError {
        public let pendingUserIds: [UserId]
        public let activeMemberUserIds: [UserId]

        public init(
            pendingUserIds: [UserId],
            activeMemberUserIds: [UserId],
            underlyingError: Error? = nil
        ) {
            self.pendingUserIds = pendingUserIds
            self.activeMemberUserIds = activeMemberUserIds
            if let underlyingError {
                super.init(with: underlyingError)
            } else {
                super.init("Selected users are already invited or members of this group.")
            }
        }

        override public var localizedDescription: String {
            if !pendingUserIds.isEmpty {
                return "Selected users have already been invited to this group."
            }
            return "Selected users are already members of this group."
        }
    }
}
