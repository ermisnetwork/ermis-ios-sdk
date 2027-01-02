//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared
import CryptoKit

/// Selects the local database namespace used by an Ermis client.
///
/// `.automatic` preserves source compatibility: the public `ErmisClient` initializer resolves it
/// to `.user(token.userId)` when a token is supplied and `.inMemory` before authentication.
public enum ErmisLocalStorageScope: Equatable {
    case automatic
    case inMemory
    case user(UserId)
}

public enum E2eeMlsRolloutMetricName: String, Codable, Sendable {
    case externalJoinFallback = "external_join_fallback"
    case delayedCommit = "delayed_commit"
}

public enum E2eeMlsRolloutMetricOutcome: String, Codable, Sendable {
    case attempt
    case success
    case failure
    case disabled
}

public enum E2eeMlsRolloutMetricReason: String, Codable, Sendable {
    case noMatchingKeyPackage = "no_matching_key_package"
    case activeMemberRecovery = "active_member_recovery"
    case rolloutDisabled = "rollout_disabled"
    case processError = "process_error"
    case historicalReplayDisabled = "historical_replay_disabled"
}

public struct E2eeMlsRolloutMetricObservation: Codable, Equatable, Sendable {
    public let name: E2eeMlsRolloutMetricName
    public let outcome: E2eeMlsRolloutMetricOutcome
    public let reason: E2eeMlsRolloutMetricReason?

    public init(
        name: E2eeMlsRolloutMetricName,
        outcome: E2eeMlsRolloutMetricOutcome,
        reason: E2eeMlsRolloutMetricReason? = nil
    ) {
        self.name = name
        self.outcome = outcome
        self.reason = reason
    }
}

public struct E2eeMlsRolloutControls {
    public static let defaultMaxDecryptWorkers: Int = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount - 1))

    public static func clampedMaxDecryptWorkers(_ requested: Int) -> Int {
        min(4, max(1, requested))
    }

    public var historicalReplayEnabled: Bool
    public var partialWelcomeFallbackEnabled: Bool
    public var groupInfoRepairEnabled: Bool
    public var clientTelemetryEnabled: Bool
    public var epochArchiveEnabled: Bool
    /// Bounded worker pool size for Wave 2 parallel multi-scope offline decryption (`1...4`).
    /// Set to `1` as an instant runtime kill-switch back to strict single-worker serial decryption.
    public var maxDecryptWorkers: Int {
        didSet {
            let clamped = Self.clampedMaxDecryptWorkers(maxDecryptWorkers)
            if maxDecryptWorkers != clamped {
                maxDecryptWorkers = clamped
            }
        }
    }
    public var metricObserver: ((E2eeMlsRolloutMetricObservation) -> Void)?

    public init(
        historicalReplayEnabled: Bool = true,
        partialWelcomeFallbackEnabled: Bool = true,
        groupInfoRepairEnabled: Bool = true,
        clientTelemetryEnabled: Bool = true,
        epochArchiveEnabled: Bool = false,
        metricObserver: ((E2eeMlsRolloutMetricObservation) -> Void)? = nil,
        maxDecryptWorkers: Int = E2eeMlsRolloutControls.defaultMaxDecryptWorkers
    ) {
        self.historicalReplayEnabled = historicalReplayEnabled
        self.partialWelcomeFallbackEnabled = partialWelcomeFallbackEnabled
        self.groupInfoRepairEnabled = groupInfoRepairEnabled
        self.clientTelemetryEnabled = clientTelemetryEnabled
        self.epochArchiveEnabled = epochArchiveEnabled
        self.metricObserver = metricObserver
        self.maxDecryptWorkers = Self.clampedMaxDecryptWorkers(maxDecryptWorkers)
    }
}

/// A configuration object used to configure a `ErmisClient` instance.
///
/// The default configuration can be changed the following way:
///   ```
///     var config = ErmisClientConfig()
///     config.isLocalStorageEnabled = false
///     config.channel.keystrokeEventTimeout = 15
///   ```
///
public struct ErmisClientConfig {
    /// The `APIKey` unique for your chat app.
    public let apiKey: APIKey
    public var isErmis: Bool = false

    /// Explicit host application semantic version (`X-Ermis-Client-Version`).
    /// When `nil`, defaults safely from `Bundle.main`'s `CFBundleShortVersionString`.
    /// Never substituted with `sdkVersion`.
    public var clientVersion: String?

    /// Explicit host application positive numeric build (`X-Ermis-Client-Build`, `UInt64 > 0`).
    /// When `nil`, defaults safely from `Bundle.main`'s `CFBundleVersion` when it parses as a positive integer.
    /// Never substituted with `sdkVersion`.
    public var clientBuild: UInt64?

    /// SDK library version sent via `X-Ermis-Sdk-Version`, kept strictly separate from host app version/build.
    public var sdkVersion: String = ErmisClientVersionMetadata.defaultSdkVersion

    /// Resolved client/SDK version metadata sent in Ermis HTTP request headers (`B05B`).
    public var resolvedClientVersionMetadata: ErmisClientVersionMetadata {
        ErmisClientVersionMetadata.resolve(
            explicitClientVersion: clientVersion,
            explicitClientBuild: clientBuild,
            explicitSdkVersion: sdkVersion,
            infoDictionary: Bundle.main.infoDictionary
        )
    }

    /// Independent, fail-closed controls for staged MLS replay, fallback, and repair rollout.
    public var e2eeMlsRolloutControls = E2eeMlsRolloutControls()

    /// Enables the B07 `UnifiedSyncScheduler` across global sync, channel sync, and E2EE scope sync.
    ///
    /// Defaults to `true`. Set to `false` to roll back cleanly to the pre-B07 legacy coordinator path
    /// without any wire protocol or database schema changes.
    public var unifiedSyncSchedulerEnabled: Bool = true

    /// Tuning parameters (bounded concurrency, reserved foreground slots, reconnect debounce,
    /// anti-starvation fairness, and 429 retry/circuit-breaker settings) for `UnifiedSyncScheduler`.
    public var unifiedSyncSchedulerConfig = UnifiedSyncSchedulerConfig()

    /// Multi-dimensional bounding configuration for DEC084 Batch External Join (`B08`).
    ///
    /// Automatically selects `.constrained` (`12` items, `<= 2 MiB`) for app extensions (NSE) and
    /// low-RAM devices, and `.standard` (`25` items, `<= 8 MiB`) otherwise. Batch mode runs ONLY
    /// when both `batchExternalJoinConfig.clientFeatureEnabled` and server
    /// `capabilities.features.batchExternalJoin` are `true`.
    public var batchExternalJoinConfig = BatchExternalJoinConfig.automatic()

    /// Compatibility for expired leaves already in a Welcome/External Join tree (enabled by default).
    /// Keeps signatures, not-before, lifetime bounds and fresh Add validation strict.
    /// The setting is immutable for the MLS owner created from this configuration.
    public var e2eeAllowExpiredJoinTreeLeaves: Bool = true

    public var applicationGroupIdentifier: String? {
        didSet {
            localStorageFolderURL = Self.initLocalStorageFolderURL(groupIdentifier: applicationGroupIdentifier)
        }
    }

    /// The folder `ErmisClient` uses to store its local cache files.
    public var localStorageFolderURL: URL? = {
        Self.initLocalStorageFolderURL(groupIdentifier: nil)
    }()

    /// Optional explicit local environment scope override (e.g. QA clones or isolated unit tests).
    /// When `nil`, storage is automatically scoped by `(endpointEnviroment.baseURL, apiKey)` v2 hash.
    public var localStorageNamespace: String?

    /// Canonical cross-platform v2 storage scope configuration for this client.
    public var storageScopeConfig: MlsStorageScopeConfig {
        MlsStorageScopeConfig(
            backendBaseUrl: endpointEnviroment.baseURL.absoluteString,
            apiKey: apiKey.apiKeyString,
            projectId: "",
            userId: "",
            explicitNamespace: localStorageNamespace ?? ""
        )
    }

    /// 128-bit lowercase hex v2 scope hash matching Web TS, `uhm-web-rs`, and Android.
    public var storageScopeHash: String {
        MlsStorageScope.computeScopeHash(storageScopeConfig)
    }

    /// Locked legacy adoption policy: ONLY `https://api-trieve.ermis.network` without an explicit
    /// `localStorageNamespace` override may adopt pre-v2 unscoped legacy stores.
    public var allowsLegacyProductionStorageAdoption: Bool {
        let hasExplicit = localStorageNamespace?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return !hasExplicit && MlsStorageScope.isLegacyProductionOrigin(endpointEnviroment.baseURL.absoluteString)
    }

    /// Effective namespace identifier used for Keychain device-ID binding & shared blocked-user snapshots.
    var effectiveStorageNamespace: String {
        if let explicit = localStorageNamespace, !explicit.isEmpty {
            return explicit
        }
        return "v2:\(storageScopeHash)"
    }

    var namespacedUserDefaults: UserDefaults? {
        guard let namespace = localStorageNamespace, !namespace.isEmpty else { return nil }
        let name = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
        return UserDefaults(suiteName: "network.ermis.chat.scopes." + name)
    }

    /// Shared domain-scoped `UserDefaults` that stays inside the entitled App Group suite so
    /// Main App, Notification Service Extension, and Share Extension always read/write the exact same store.
    var resolvedUserDefaults: UserDefaults {
        if let explicitDefaults = namespacedUserDefaults {
            return explicitDefaults
        }
        let backing = applicationGroupIdentifier.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        return MlsScopedUserDefaults(backing: backing, keyPrefix: "scope_v2:\(storageScopeHash):")
    }

    var unscopedLocalStorageFolderURL: URL? {
        localStorageFolderURL
    }

    var unscopedMlsStorageFolderURL: URL? {
        Self.initMlsStorageFolderURL(groupIdentifier: applicationGroupIdentifier)
    }

    var resolvedLocalStorageFolderURL: URL? {
        scopedStorageURL(localStorageFolderURL)
    }

    private func scopedStorageURL(_ url: URL?) -> URL? {
        if let namespace = localStorageNamespace, !namespace.isEmpty {
            let name = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
            return url?.appendingPathComponent("scopes", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        }
        return url?.appendingPathComponent("scopes", isDirectory: true)
            .appendingPathComponent("v2_\(storageScopeHash)", isDirectory: true)
    }

    /// MLS provider state is durable security state rather than a user-visible document or an
    /// evictable cache. Keep it in Application Support even while the legacy chat cache remains in
    /// Documents for source compatibility.
    var mlsStorageFolderURL: URL? {
        scopedStorageURL(Self.initMlsStorageFolderURL(groupIdentifier: applicationGroupIdentifier))
    }

    /// E2EE attachment ciphertext and multipart staging are durable, non-evictable transfer
    /// state. Keep them in Application Support, separate from the general attachment cache.
    var e2eeAttachmentStorageFolderURL: URL? {
        mlsStorageFolderURL?
            .appendingPathComponent("E2EEAttachments", isDirectory: true)
    }

    /// Shared container directory used by the Share Extension to stage outgoing files so the
    /// main app can render local previews, encrypt/upload E2EE attachments, and resend safely.
    public var sharedAttachmentsFolderURL: URL? {
        resolvedLocalStorageFolderURL?
            .appendingPathComponent("SharedPendingAttachments", isDirectory: true)
    }

    /// Shared local attachment storage directory used by `AttachmentQueueUploader`.
    var localAttachmentsStorageFolderURL: URL? {
        resolvedLocalStorageFolderURL?
            .appendingPathComponent("LocalAttachments", isDirectory: true)
    }

    /// Authentication-aware storage scope. Do not share one on-disk cache between users.
    public var localStorageScope: ErmisLocalStorageScope = .automatic

    static func initLocalStorageFolderURL(groupIdentifier: String?) -> URL? {
#if os(macOS)
        let urls = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        return urls.first.map { $0.appendingPathComponent("network.ermis.ermisChat") }
#else
        if let groupIdentifier = groupIdentifier {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) {
                return url
            }
            log
                .error(
                    "Chat is configured to use the App Group: \(groupIdentifier) but the target seems to be not configured correctly"
                )
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
#endif
    }

    static func initMlsStorageFolderURL(groupIdentifier: String?) -> URL? {
#if !os(macOS)
        if let groupIdentifier {
            guard let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: groupIdentifier
            ) else {
                log.error(
                    "Chat is configured to use the App Group: \(groupIdentifier) but the target seems to be not configured correctly"
                )
                return nil
            }
            return container
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("network.ermis.ermisChat", isDirectory: true)
        }
#endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("network.ermis.ermisChat", isDirectory: true)
    }

    /// The datacenter `ErmisClient` uses for connecting.
    public var endpointEnviroment: EndpointEnviroment

    /// Determines whether `ErmisClient` caches the data locally. This makes it possible to browse the existing chat data also
    /// when the internet connection is not available.
    public var isLocalStorageEnabled: Bool = true

    /// If set to `true`, `ErmisClient` resets the local cache on the start.
    ///
    /// You should set `shouldFlushLocalStorageOnStart = true` every time the changes in your code makes the local cache invalid.
    ///
    ///
    public var shouldFlushLocalStorageOnStart: Bool = false

    /// Advanced settings for the local caching and model serialization.
    public var localCaching = LocalCaching()

    /// Flag for setting a ErmisClient instance in connection-less mode.
    /// A connection-less client is not able to connect to websocket and will not
    /// receive websocket events. It can still observe and mutate database.
    /// This flag is automatically set to `false` for app extensions
    /// **Warning**: There should be at max 1 active client at the same time, else it can lead to undefined behavior.
    public var isClientInActiveMode: Bool

    /// Controls whether `ErmisClient` initializes the local OpenMLS database on startup.
    /// Defaults to `true` (required for the main app and Notification Service Extension).
    /// Share Extensions operating in passive handoff mode set this to `false` to avoid
    /// cross-process OpenMLS SQLite lock contention while staging pending messages for the main app.
    public var shouldInitializeMls: Bool = true

    /// If set to `true`, the `ErmisClient` will try to stay connected while app is backgrounded.
    /// If set to `false`, websocket disconnects immediately when app is backgrounded.
    ///
    /// This flag aims to reduce unnecessary reconnections while quick app switches,
    /// like when a user just checks a notification or another app.
    /// `ErmisClient` starts a background task to keep the connection alive,
    /// and disconnects when background task expires.
    /// `ErmisClient` tries to stay connected while in background up to 5 minutes.
    /// Usually, disconnection occurs around 2-3 minutes.
    ///
    /// - Important: If you're using manual connection flow (`shouldConnectAutomatically` set to `false`), this flag is ineffective.
    /// You should handle connection manually when sending app to background
    /// or opening app from background.
    ///
    /// Default value is `true`
    public var continueConnectSocketInBackground = true

    /// Creates a new instance of `ErmisClientConfig`.
    ///
    /// - Parameter apiKey: The API key of the chat app the `ErmisClient` connects to.
    ///

    /// Allows to inject a custom API client for uploading attachments, if not specified, `ErmisUploadClient` is used.
    /// If a custom `Uploader` is provided, the custom `UploadClient` won't be used. You should use 1 of them only.
    public var customUploadClient: UploadClient?

    /// Allows to inject a custom attachment uploader. It can be used to have more
    /// control than `UploadClient` to allow changing the attachment payload.
    /// This overrides the custom `UploadClient`. You should use 1 of them only.
    public var customUploader: Uploader?

    /// Uses Bellboy's `presign -> direct storage PUT -> confirm` flow for standard attachments.
    /// It remains disabled by default until the host has completed its Bellboy/R2 rollout matrix.
    public var isStandardPresignedUploadEnabled = false

    /// Allows the default uploader to use the legacy Bellboy multipart proxy only when presign
    /// fails before a storage PUT can have succeeded. It never falls back after an ambiguous PUT.
    public var allowsLegacyStandardUploadFallback = true

    /// Uses authenticated byte-range decryption for every opaque E2EE video playback.
    ///
    /// This is enabled by default and does not depend on file size or duration. Set it to `false`
    /// to roll playback back to the verified whole-original download lane. Explicit downloads,
    /// sharing, forwarding, and range transport failures continue to use the whole-original lane.
    public var isE2eeRangeStreamingEnabled = true

    /// Returns the largest attachment plaintext accepted by the client.
    ///
    /// Bellboy accepts attachment ciphertext up to 2 GiB. The client limit is slightly
    /// smaller so the E2EE V1 frame headers and authentication tags still fit below that cap.
    public var maxAttachmentSize: Int64 {
        2_147_287_040
    }

    /// Returns the largest E2EE attachment plaintext accepted by the V1 frame contract.
    ///
    /// The exact value accounts for the 24-byte authenticated framing overhead of every
    /// 256 KiB frame under Bellboy's 2 GiB ciphertext cap.
    public var maxE2eeAttachmentSize: Int64 {
        2_147_287_040
    }

    /// Maximum number of user-selected attachments permitted in a single message
    /// across both Standard and E2EE channels.
    public var maxAttachmentsPerMessage: Int = 50

    /// Default maximum number of Unicode scalar characters permitted in a single message.
    public static let defaultMaxMessageLength: Int = 10_000

    /// Maximum number of Unicode scalar characters permitted in a single message
    /// across both Standard and E2EE channels (aligned with Bellboy `chars().count()`).
    public var maxMessageLength: Int = ErmisClientConfig.defaultMaxMessageLength

    /// Resolves the effective max message length for a channel, honoring a positive channel config
    /// override when provided and falling back to the client config limit (default 10,000).
    public static func resolveMaxMessageLength(channelLimit: Int?, clientLimit: Int?) -> Int {
        if let channelLimit, channelLimit > 0 {
            return channelLimit
        }
        if let clientLimit, clientLimit > 0 {
            return clientLimit
        }
        return defaultMaxMessageLength
    }

    /// Counts characters using Unicode scalar values to match Bellboy's Rust `text.chars().count()`.
    public static func messageCharacterCount(_ text: String) -> Int {
        text.unicodeScalars.count
    }

    /// Allows to inject a custom API client for downloading attachments, if not specified, `ErmisDownloadClient` is used.
    /// If a custom `Downloader` is provided, the custom `DownloadClient` won't be used. You should use 1 of them only.
    public var customDownloadClient: DownloadClient?

    /// Allows to inject a custom attachment downloader. It can be used to have more
    /// control than `DownloadClient` to allow changing the attachment payload.
    /// This overrides the custom `DownloadClient`. You should use 1 of them only.
    public var customDownloader: Downloader?

    /// A component that can be used to change an attachment which was successfully uploaded.
    public var uploadedAttachmentPostProcessor: UploadedAttachmentPostProcessor?

    /// Specifies the visibility of deleted messages.
    public enum DeletedMessageVisibility: String, CustomStringConvertible, CustomDebugStringConvertible {
        /// All deleted messages are always hidden.
        case alwaysHidden
        /// Deleted message by current user are visible, other deleted messages are hidden.
        case visibleForCurrentUser
        /// Deleted messages are always visible.
        case alwaysVisible

        public var description: String {
            rawValue
        }

        public var debugDescription: String {
            rawValue
        }
    }

    /// Specifies the visibility of deleted messages.
    /// By default, all deleted messages are visible with their content hidden.
    public var deletedMessagesVisibility: DeletedMessageVisibility = .alwaysHidden

    /// Specifies whether `shadowed` messages should be shown in Message list.
    public var shouldShowShadowedMessages = false

    /// The timeout interval determines the network request timeout interval for all tasks within sessions based on this configuration.
    /// It controls how long (in seconds) a network task should wait for additional data to arrive before giving up
    public var timeoutIntervalForRequest: TimeInterval = 30

    /// Enable/Disable local filtering for Channel lists. When enabled,
    /// whenever a new channel is created,/updated the SDK will try to
    /// match the channel list filter automatically.
    public var isChannelAutomaticFilteringEnabled: Bool = true

    /// The `URLSessionConfiguration` being used as default configuration for the `APIClient` and
    /// `WebSocketClient`
    public var urlSessionConfiguration: URLSessionConfiguration = .default

    /// How many hours the unsent actions should be queued for sending when the internet connection is available.
    public var queuedActionsMaxHoursThreshold: Int = 12

    public init(
        apiKey: APIKey,
        endpointEnviroment: EndpointEnviroment,
        isErmis: Bool
    ) {
        self.apiKey = apiKey
        self.endpointEnviroment = endpointEnviroment
        self.isErmis = isErmis
        isClientInActiveMode = !Bundle.main.isAppExtension
    }
}

extension ErmisClientConfig {
    /// Creates a new instance of `ErmisClientConfig`.
    ///
    /// - Warning: ⚠️ The provided `apiKeyString` must not empty, otherwise an assertion failure is triggered.
    ///
    /// - Parameter apiKeyString: The string with API key of the chat app the `ErmisClient` connects to.
    /// - Parameter endpointEnviroment: The `EndpointEnviroment` that `ErmisClient` connects to.
    /// - Parameter isErmis: The flag to check current app is Ermis App or other App.
    public init(apiKeyString: String,
                endpointEnviroment: EndpointEnviroment,
                isErmis: Bool = false) {
        self.init(apiKey: APIKey(apiKeyString),
                  endpointEnviroment: endpointEnviroment,
                  isErmis: isErmis)
    }
}

extension ErmisClientConfig {
    /// Advanced settings for the local caching and model serialization.
    public struct LocalCaching: Equatable {
        /// `Channel` specific local caching and model serialization settings.
        public var channel = Channel()
    }

    /// `Channel` specific local caching and model serialization settings.
    public struct Channel: Equatable {
        /// Limit the max number of watchers included in `Channel.lastActiveWatchers`.
        public var lastActiveWatchersLimit = 1000
        /// Limit the max number of members included in `Channel.lastActiveMembers`.
        public var lastActiveMembersLimit = 1000
        /// Limit the max number of messages included in `Channel.latestMessages`.
        public var latestMessagesLimit = 5
    }
}

/// A struct representing an API key of the chat app.
///
public struct APIKey: Equatable {
    /// The string representation of the API key
    public let apiKeyString: String

    /// Creates a new `APIKey` from the provided string. Fails, if the string is empty.
    ///
    /// - Warning: The `apiKeyString` must not empty, otherwise an assertion failure is raised.
    ///
    public init(_ apiKeyString: String) {
        log.assert(apiKeyString.isEmpty == false, "APIKey can't be initialize with an empty string.")
        self.apiKeyString = apiKeyString
    }
}
