//
// Copyright 2025 Ermis Inc.
//

import CoreData
import CryptoKit
import Foundation
import ErmisShared

/// A factory component to help build all `ErmisClient` dependencies.
class ErmisClientFactory {
    let config: ErmisClientConfig
    // In the future we could remove the `Environment` struct,
    // since it is a bit redundant now that we have a factory.
    let environment: ErmisClient.Environment

    init(config: ErmisClientConfig, environment: ErmisClient.Environment) {
        self.config = config
        self.environment = environment
    }

    func makeUrlSessionConfiguration() -> URLSessionConfiguration {
        let configuration = config.urlSessionConfiguration
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = config.timeoutIntervalForRequest
        return configuration
    }

    func makeApiClientRequestEncoder() -> RequestEncoder {
        let encoder = environment.requestEncoderBuilder(config.endpointEnviroment.baseURL,
                                                        config.endpointEnviroment.authURL,
                                                        config.endpointEnviroment.stickerURL,
                                                        config.apiKey)
        if let defaultEncoder = encoder as? DefaultRequestEncoder {
            defaultEncoder.clientVersionMetadata = config.resolvedClientVersionMetadata
        }
        return encoder
    }

    func makeWebSocketRequestEncoder() -> RequestEncoder {
        let encoder = environment.requestEncoderBuilder(config.endpointEnviroment.webSocketURL,
                                                        config.endpointEnviroment.authURL,
                                                        config.endpointEnviroment.stickerURL,
                                                        config.apiKey)
        if let defaultEncoder = encoder as? DefaultRequestEncoder {
            defaultEncoder.clientVersionMetadata = config.resolvedClientVersionMetadata
        }
        return encoder
    }

    func makeApiClient(
        encoder: RequestEncoder,
        urlSessionConfiguration: URLSessionConfiguration
    ) -> APIClient {
        let decoder = environment.requestDecoderBuilder()
        let uploader = config.customUploader ?? ErmisUploader(
            uploadClient: config.customUploadClient ?? ErmisUploadClient(
                encoder: encoder,
                decoder: decoder,
                sessionConfiguration: urlSessionConfiguration,
                isStandardPresignedUploadEnabled: config.isStandardPresignedUploadEnabled,
                allowsLegacyStandardUploadFallback: config.allowsLegacyStandardUploadFallback
            )
        )

        let downloader = config.customDownloader ?? ErmisDownloader(
            client: config.customDownloadClient ?? ErmisDownloadClient(
                sessionConfiguration: urlSessionConfiguration
            )
        )

        let apiClient = environment.apiClientBuilder(
            urlSessionConfiguration,
            encoder,
            decoder,
            uploader,
            downloader
        )
        return apiClient
    }

    func makeWebSocketClient(
        requestEncoder: RequestEncoder,
        urlSessionConfiguration: URLSessionConfiguration,
        eventNotificationCenter: EventNotificationCenter,
        rootProjectId: String
    ) -> WebSocketClient? {
        environment.webSocketClientBuilder?(
            urlSessionConfiguration,
            rootProjectId,
            requestEncoder,
            EventDecoder(),
            eventNotificationCenter
        )
    }

    func makeDatabaseContainer() -> DatabaseContainer {
        do {
            if config.isLocalStorageEnabled, config.localStorageScope != .inMemory {
                guard let storeURL = config.resolvedLocalStorageFolderURL else {
                    throw ClientError.MissingLocalStorageURL()
                }

                // Create the folder if needed
                try FileManager.default.createDirectory(
                    at: storeURL,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
                try MlsStorageScope.validateOrStampDirectory(
                    storeURL,
                    config: config.storageScopeConfig,
                    adoptedFromLegacy: false
                )

                let dbFileURL: URL
                switch config.localStorageScope {
                case .automatic:
                    // Internal/test initializers can still reach this branch. Preserve the legacy
                    // API-key path; the public initializer always resolves `.automatic` first.
                    dbFileURL = storeURL.appendingPathComponent(config.apiKey.apiKeyString)
                    log.info("mls_storage_checkpoint mode=legacy_disk result=selected", subsystems: .mls)
                case .inMemory:
                    preconditionFailure("The in-memory scope must not create an on-disk store.")
                case .user(let userId):
                    let userNamespace = Self.storageNamespace(apiKey: config.apiKey.apiKeyString, userId: userId)
                    let userFolder = storeURL
                        .appendingPathComponent("users", isDirectory: true)
                        .appendingPathComponent(userNamespace, isDirectory: true)
                    try FileManager.default.createDirectory(
                        at: userFolder,
                        withIntermediateDirectories: true,
                        attributes: nil
                    )
                    dbFileURL = userFolder.appendingPathComponent("ermis.sqlite")
                    if config.allowsLegacyProductionStorageAdoption,
                       let unscopedStoreURL = config.unscopedLocalStorageFolderURL {
                        do {
                            try adoptLegacyProductionCoreDataStoreIfNeeded(
                                unscopedStoreURL: unscopedStoreURL,
                                userNamespace: userNamespace,
                                destinationURL: dbFileURL,
                                userId: userId
                            )
                        } catch {
                            // A transient legacy migration error (e.g. SQLITE_BUSY / extension race)
                            // must NEVER downgrade the account's real on-disk Core Data store to .inMemory.
                            log.error("Legacy Core Data migration failed transiently (\(error)); continuing with on-disk account store.", subsystems: .database)
                        }
                    }
                    log.info("mls_storage_checkpoint mode=account_disk result=selected", subsystems: .mls)
                }
                return environment.databaseContainerBuilder(
                    .onDisk(databaseFileURL: dbFileURL),
                    config.shouldFlushLocalStorageOnStart,
                    config.isClientInActiveMode, // Only reset Ephemeral values in active mode
                    config.localCaching,
                    config.deletedMessagesVisibility,
                    config.shouldShowShadowedMessages
                )
            }

        } catch is ClientError.MissingLocalStorageURL {
            log.error("mls_storage_checkpoint mode=memory result=path_unavailable", subsystems: .mls)
            log.assertionFailure("The URL provided in ErmisClientConfig can't be `nil`. Falling back to the in-memory option.")

        } catch {
            log.error("mls_storage_checkpoint mode=memory result=setup_failed", subsystems: .mls)
            log.error("Failed to initialize the local storage with error: \(error). Falling back to the in-memory option.")
        }

        log.info("mls_storage_checkpoint mode=memory result=selected", subsystems: .mls)
        return environment.databaseContainerBuilder(
            .inMemory,
            config.shouldFlushLocalStorageOnStart,
            config.isClientInActiveMode, // Only reset Ephemeral values in active mode
            config.localCaching,
            config.deletedMessagesVisibility,
            config.shouldShowShadowedMessages
        )
    }

    static func storageNamespace(apiKey: String, userId: UserId) -> String {
        SHA256.hash(data: Data("\(apiKey)\u{0}\(userId)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func migrationUserDefaults() -> UserDefaults {
        config.resolvedUserDefaults
    }

    /// Zero-data-loss adoption of pre-v2 unscoped Core Data stores ONLY on `https://api-trieve.ermis.network`.
    /// Checks the pre-v2 user-scoped store (`users/<userNamespace>/ermis.sqlite`) first, then the
    /// oldest API-key-only store (`<apiKey>`). Never mutates or deletes pre-v2 source files.
    private func adoptLegacyProductionCoreDataStoreIfNeeded(
        unscopedStoreURL: URL,
        userNamespace: String,
        destinationURL: URL,
        userId: UserId
    ) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destinationURL.path) else { return }

        let legacyUserStoreURL = unscopedStoreURL
            .appendingPathComponent("users", isDirectory: true)
            .appendingPathComponent(userNamespace, isDirectory: true)
            .appendingPathComponent("ermis.sqlite")

        if fm.fileExists(atPath: legacyUserStoreURL.path) {
            let lockURL = destinationURL.deletingLastPathComponent().appendingPathComponent(".legacy-v2-adopt.lock")
            let lockFd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
            if lockFd >= 0 { flock(lockFd, LOCK_EX) }
            defer {
                if lockFd >= 0 {
                    flock(lockFd, LOCK_UN)
                    close(lockFd)
                }
            }
            guard !fm.fileExists(atPath: destinationURL.path) else { return }
            try MlsStorageScope.copySqliteTripleAtomically(from: legacyUserStoreURL, to: destinationURL)
            if let storeRoot = config.resolvedLocalStorageFolderURL {
                try? MlsStorageScope.writeMetaAtomic(
                    MlsStorageScope.buildScopeMeta(config.storageScopeConfig, adoptedFromLegacy: true),
                    to: storeRoot.appendingPathComponent(MlsStorageScope.metaFileName)
                )
            }
            log.info("Adopted pre-v2 production Core Data store into v2 domain scope.", subsystems: .database)
            return
        }

        try migrateLegacyStoreIfOwned(
            legacyURL: unscopedStoreURL.appendingPathComponent(config.apiKey.apiKeyString),
            destinationURL: destinationURL,
            userId: userId
        )
    }

    /// Moves the old API-key-only Core Data store when its CurrentUserDTO proves ownership, or when
    /// a logged-out legacy store has preserved `MessageDecryptDTO` rows and this installation's
    /// `MlsDeviceIdStore` proves ownership for `userId`. A mismatch is quarantined at the legacy path.
    func migrateLegacyStoreIfOwned(
        legacyURL: URL,
        destinationURL: URL,
        userId: UserId,
        deviceIdStore: MlsDeviceIdStore? = nil
    ) throws {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: destinationURL.path),
              fileManager.fileExists(atPath: legacyURL.path) else { return }

        let defaults = migrationUserDefaults()
        let markerKey = "ermis_user_store_migration_v1_\(Self.storageNamespace(apiKey: config.apiKey.apiKeyString, userId: userId))"
        guard defaults.object(forKey: markerKey) == nil,
              UserDefaults.standard.object(forKey: markerKey) == nil else { return }

        // Coordinate Main App and Share/Notification Extensions with an advisory file lock so
        // concurrent post-upgrade launches never race on the legacy SQLite store.
        let lockURL = destinationURL.deletingLastPathComponent().appendingPathComponent(".legacy-migration.lock")
        let lockFd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        if lockFd >= 0 {
            flock(lockFd, LOCK_EX)
        }
        defer {
            if lockFd >= 0 {
                flock(lockFd, LOCK_UN)
                close(lockFd)
            }
        }

        // Re-check after acquiring lock in case another process just completed migration.
        guard !fileManager.fileExists(atPath: destinationURL.path),
              fileManager.fileExists(atPath: legacyURL.path),
              defaults.object(forKey: markerKey) == nil,
              UserDefaults.standard.object(forKey: markerKey) == nil else { return }

        guard let modelURL = Bundle.ermisChat.url(forResource: "ErmisChatModel", withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: modelURL) else {
            throw ClientError("Unable to load the Core Data model for legacy-store migration.")
        }

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let options: [AnyHashable: Any] = [
            NSMigratePersistentStoresAutomaticallyOption: true,
            NSInferMappingModelAutomaticallyOption: true
        ]
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: legacyURL,
            options: options
        )
        defer { try? coordinator.remove(store) }

        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        var ownerMatches = false
        var hasForeignCurrentUser = false
        var hasPreservedDecrypts = false
        var inspectionError: Error?
        context.performAndWait {
            do {
                let request = NSFetchRequest<NSManagedObject>(entityName: "CurrentUserDTO")
                let currentUsers = try context.fetch(request)
                if !currentUsers.isEmpty {
                    let matched = currentUsers.contains { currentUser in
                        guard let users = currentUser.value(forKey: "users") as? NSSet else { return false }
                        return users.compactMap { $0 as? NSManagedObject }
                            .contains { userObject in
                                let entityKeys = userObject.entity.attributesByName.keys
                                let storedId = entityKeys.contains("id")
                                    ? (userObject.value(forKey: "id") as? String)
                                    : (entityKeys.contains("userId") ? (userObject.value(forKey: "userId") as? String) : nil)
                                return storedId == userId
                            }
                    }
                    ownerMatches = matched
                    hasForeignCurrentUser = !matched
                } else {
                    // Legacy logout deleted CurrentUserDTO while intentionally preserving MessageDecryptDTO.
                    let decryptRequest = NSFetchRequest<NSManagedObject>(entityName: "MessageDecryptDTO")
                    decryptRequest.fetchLimit = 1
                    hasPreservedDecrypts = !(try context.fetch(decryptRequest)).isEmpty
                }
            } catch {
                inspectionError = error
            }
        }
        if let inspectionError { throw inspectionError }
        if !ownerMatches && !hasForeignCurrentUser && hasPreservedDecrypts {
            let resolvedDeviceStore = deviceIdStore ?? MlsDeviceIdStore(defaults: defaults)
            if resolvedDeviceStore.canonicalDeviceId(for: userId, createIfNeeded: false) != nil {
                ownerMatches = true
                log.info("Legacy Core Data store had post-logout preserved decrypts owned by authenticated MLS installation; allowing migration.", subsystems: .database)
            }
        }
        guard ownerMatches else {
            defaults.set("quarantined", forKey: markerKey)
            log.warning("Legacy Core Data store owner did not match the authenticated user; leaving it quarantined.", subsystems: .database)
            return
        }

        _ = try coordinator.migratePersistentStore(
            store,
            to: destinationURL,
            options: options,
            withType: NSSQLiteStoreType
        )
        defaults.set("migrated", forKey: markerKey)
        log.info("Migrated the legacy Core Data store into a user-scoped namespace.", subsystems: .database)
    }

    func makeEventNotificationCenter(
        databaseContainer: DatabaseContainer,
        currentUserId: @escaping () -> UserId?
    ) -> EventNotificationCenter {
        let center = environment.notificationCenterBuilder(databaseContainer)
        let middlewares: [EventMiddleware] = [
            EventDataProcessorMiddleware(),
            TypingStartCleanupMiddleware(
                emitEvent: { [weak center] in center?.process($0) }
            ),
            ChannelReadUpdaterMiddleware(
                newProcessedMessageIds: { [weak center] in center?.newMessageIds ?? [] }
            ),
            UserTypingStateUpdaterMiddleware(),
            ChannelTopicEventMiddleware (),
            ChannelTruncatedEventMiddleware(),
            MemberEventMiddleware(),
            UserChannelBanEventsMiddleware(),
            UserWatchingEventMiddleware(),
            UserUpdateMiddleware(),
            ChannelVisibilityEventMiddleware(),
            EventDTOConverterMiddleware()
        ]

        center.add(middlewares: middlewares)

        return center
    }
}
