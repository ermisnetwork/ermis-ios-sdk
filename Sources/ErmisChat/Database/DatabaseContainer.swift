//
// Copyright 2025 Ermis Inc.
//

import CoreData
import Foundation

/// Convenience subclass of `NSPersistentContainer` allowing easier setup of the database stack.
class DatabaseContainer: NSPersistentContainer {
    enum Kind: Equatable {
        /// The database lives only in memory. This option is used typically for anonymous users, when the local
        /// persistence is not enabled, or in tests.
        case inMemory

        /// The database file is stored on the disk and is persisted between application launches.
        case onDisk(databaseFileURL: URL)
    }

    /// We use `writableContext` for having just one place to save changes
    /// so it’s not possible to have conflicts when saving payloads from various sources.
    /// All writes are happening serially using this context and its `write { }` methods.
    lazy var writableContext: NSManagedObjectContext = {
        let context = newBackgroundContext()
        context.automaticallyMergesChangesFromParent = true
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.perform { [localCachingSettings, deletedMessageVisibility, shouldShowShadowedMessages, blockedUserStore, profileSnapshotVersionStore] in
            context.localCachingSettings = localCachingSettings
            context.deletedMessagesVisibility = deletedMessageVisibility
            context.shouldShowShadowedMessages = shouldShowShadowedMessages
            context.blockedUserStore = blockedUserStore
            context.profileSnapshotVersionStore = profileSnapshotVersionStore
        }
        return context
    }()

    /// This is the same thing as `viewContext` only it doesn’t run on main thread.
    /// It’s just an optimization for removing as much as possible from the main thread.
    ///
    /// Updating DTOs from this context will lead to issues.
    /// Use `writableContext` to mutate database entities.
    ///
    /// Use this context to observe non-time sensitive changes.
    /// If you need a time sensitive context, use `viewContext` instead.
    lazy var backgroundReadOnlyContext: NSManagedObjectContext = {
        let context = newBackgroundContext()
        context.automaticallyMergesChangesFromParent = true
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.perform { [localCachingSettings, deletedMessageVisibility, shouldShowShadowedMessages, blockedUserStore, profileSnapshotVersionStore] in
            context.localCachingSettings = localCachingSettings
            context.deletedMessagesVisibility = deletedMessageVisibility
            context.shouldShowShadowedMessages = shouldShowShadowedMessages
            context.blockedUserStore = blockedUserStore
            context.profileSnapshotVersionStore = profileSnapshotVersionStore
        }
        return context
    }()

    private var loggerNotificationObserver: NSObjectProtocol?
    private let localCachingSettings: ErmisClientConfig.LocalCaching?
    private let deletedMessageVisibility: ErmisClientConfig.DeletedMessageVisibility?
    private let shouldShowShadowedMessages: Bool?
    let blockedUserStore = BlockedUserStore()
    let profileSnapshotVersionStore = ProfileSnapshotVersionStore()

    static var cachedModel: NSManagedObjectModel?

    /// All `NSManagedObjectContext`s this container owns.
    private(set) lazy var allContext: [NSManagedObjectContext] = [viewContext, backgroundReadOnlyContext, writableContext]

    /// Creates a new `DatabaseContainer` instance.
    ///
    /// The full initialization of the container is asynchronous. Use `completion` to be notified when the container
    /// finishes its initialization.
    ///
    /// - Parameters:
    ///   - kind: The kind of `DatabaseContainer` that should be created.
    ///   - shouldFlushOnStart: Flag indicating that all local data should be deleted on `DatabaseContainer` creation.
    ///   (non-recoverable operation)
    ///   - modelName: The name of the model the container loads.
    ///   - localCachingSettings: The defaults used for model serialization.
    ///
    init(
        kind: Kind,
        shouldFlushOnStart: Bool = false,
        shouldResetEphemeralValuesOnStart: Bool = true,
        modelName: String = "ErmisChatModel",
        bundle: Bundle? = .ermisChat,
        localCachingSettings: ErmisClientConfig.LocalCaching? = nil,
        deletedMessagesVisibility: ErmisClientConfig.DeletedMessageVisibility? = nil,
        shouldShowShadowedMessages: Bool? = nil
    ) {
        let managedObjectModel: NSManagedObjectModel
        if let cachedModel = Self.cachedModel {
            managedObjectModel = cachedModel
        } else {
            // It's safe to unwrap the following values because this is not settable by users and it's always a programmer error.
            let bundle = bundle ?? Bundle(for: DatabaseContainer.self)
            let modelURL = bundle.url(forResource: modelName, withExtension: "momd")!
            let model = NSManagedObjectModel(contentsOf: modelURL)!
            managedObjectModel = model
            Self.cachedModel = model
        }

        self.localCachingSettings = localCachingSettings
        deletedMessageVisibility = deletedMessagesVisibility
        self.shouldShowShadowedMessages = shouldShowShadowedMessages

        super.init(name: modelName, managedObjectModel: managedObjectModel)

        setUpPersistentStoreDescription(with: kind)

        let storageMode: String
        switch kind {
        case .inMemory: storageMode = "memory"
        case .onDisk: storageMode = "disk"
        }

        let persistentStoreCreatedCompletion: (Error?) -> Void = { [weak self] error in
            if let error = error {
                log.error("mls_storage_checkpoint mode=\(storageMode) result=load_failed", subsystems: .mls)
                log.error("Failed to initialize the local storage with error: \(error). Falling back to the in-memory option.")
                self?.setUpPersistentStoreDescription(with: .inMemory)
                self?.recreatePersistentStore { error in
                    if let error = error {
                        log.error("mls_storage_checkpoint mode=memory result=load_failed", subsystems: .mls)
                        fatalError(
                            "Failed to initialize the in-memory storage with error: \(error). This is a non-recoverable error."
                        )
                    }
                    log.info("mls_storage_checkpoint mode=memory result=loaded", subsystems: .mls)
                    if shouldResetEphemeralValuesOnStart {
                        self?.resetEphemeralValues()
                    }
                }
                return
            }
            log.info("mls_storage_checkpoint mode=\(storageMode) result=loaded", subsystems: .mls)
            if let self, let store = self.persistentStoreCoordinator.persistentStores.first {
                let disk = store.type == NSSQLiteStoreType && store.url?.path != "/dev/null"
                let exists = store.url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                let matches = store.url == self.persistentStoreDescriptions.first?.url
                log.info("mls_storage_readback disk=\(disk) file_exists=\(exists) description_matches=\(matches)", subsystems: .mls)
                if let url = store.url {
                    let parts = url.pathComponents
                    let groupIndex = parts.firstIndex(of: "AppGroup")
                    let appIndex = parts.firstIndex(of: "Application")
                    let index = groupIndex ?? appIndex
                    let container = groupIndex != nil ? "group" : (appIndex != nil ? "app" : "other")
                    let containerId = index.flatMap { parts.indices.contains($0 + 1) ? UUID(uuidString: parts[$0 + 1]) : nil }?.uuidString.lowercased() ?? "unknown"
                    log.info("mls_storage_location container=\(container) container_id=\(containerId) scoped=\(parts.contains("scopes")) account=\(parts.contains("users"))", subsystems: .mls)

                }
            }
            if shouldResetEphemeralValuesOnStart {
                self?.resetEphemeralValues()
            }
        }

        if shouldFlushOnStart {
            recreatePersistentStore(completion: persistentStoreCreatedCompletion)
        } else {
            setupPersistentStore(completion: persistentStoreCreatedCompletion)
        }

        viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        viewContext.automaticallyMergesChangesFromParent = true
        if Thread.current.isMainThread {
            viewContext.localCachingSettings = localCachingSettings
            viewContext.deletedMessagesVisibility = deletedMessagesVisibility
            viewContext.shouldShowShadowedMessages = shouldShowShadowedMessages
            viewContext.blockedUserStore = blockedUserStore
            viewContext.profileSnapshotVersionStore = profileSnapshotVersionStore
        } else {
            viewContext.perform { [viewContext, localCachingSettings, deletedMessagesVisibility, shouldShowShadowedMessages, blockedUserStore, profileSnapshotVersionStore] in
                viewContext.localCachingSettings = localCachingSettings
                viewContext.deletedMessagesVisibility = deletedMessagesVisibility
                viewContext.shouldShowShadowedMessages = shouldShowShadowedMessages
                viewContext.blockedUserStore = blockedUserStore
                viewContext.profileSnapshotVersionStore = profileSnapshotVersionStore
            }
        }

        FetchCache.clear()

        setupLoggerForDatabaseChanges()
    }

    deinit {
        if let observer = loggerNotificationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func setUpPersistentStoreDescription(with kind: Kind) {
        let description = NSPersistentStoreDescription()

        switch kind {
        case .inMemory:
            // So, it seems that on iOS 13, we have to use SQLite store with /dev/null URL, but on iOS 11 & 12
            // we have to use `NSInMemoryStoreType`.
            description.url = URL(fileURLWithPath: "/dev/null")


        case let .onDisk(databaseFileURL):
            description.url = databaseFileURL
        }
        description.setOption(true as NSNumber, forKey: NSMigratePersistentStoresAutomaticallyOption)
        description.setOption(true as NSNumber, forKey: NSInferMappingModelAutomaticallyOption)

        persistentStoreDescriptions = [description]
    }

    /// Configures shared App Group snapshot persistence for NSE and seeds the store if changed.
    func configureBlockedUsersPersistence(
        appGroupIdentifier: String?,
        namespace: String?,
        userId: String?,
        recomputePreviews: Bool = false
    ) {
        if blockedUserStore.configurePersistence(
            appGroupIdentifier: appGroupIdentifier,
            namespace: namespace,
            userId: userId
        ) {
            handleBlockedUsersChanged(recomputePreviews: recomputePreviews)
        }
    }

    /// Updates the blocked user ID set and refreshes group channel previews & observers when changed.
    func updateBlockedUserIds(
        _ ids: Set<UserId>,
        authoritative: Bool = true,
        recomputePreviews: Bool = true
    ) {
        guard blockedUserStore.replace(with: ids, authoritative: authoritative) else { return }
        handleBlockedUsersChanged(recomputePreviews: recomputePreviews)
    }

    func setUserBlocked(_ blocked: Bool, userId: UserId, recomputePreviews: Bool = true) {
        guard blockedUserStore.setBlocked(blocked, for: userId) else { return }
        handleBlockedUsersChanged(recomputePreviews: recomputePreviews)
    }

    func clearBlockedUsers(clearPersistedSnapshot: Bool = false) {
        guard blockedUserStore.clear(clearPersistedSnapshot: clearPersistedSnapshot) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: .ermisBlockedUsersDidChange, object: self)
        }
    }

    func clearProfileSnapshotVersions() {
        profileSnapshotVersionStore.clear()
    }

    func syncBlockedUsersFromDatabase(currentUserId: String?, recomputePreviews: Bool = true) {
        guard let currentUserId, !currentUserId.isEmpty else { return }
        backgroundReadOnlyContext.perform { [weak self] in
            guard let self else { return }
            let dbBlocked = BlockedUserFilter.resolveBlockedUserIdsFromDatabase(
                in: self.backgroundReadOnlyContext,
                currentUserId: currentUserId
            )
            if self.blockedUserStore.mergeSeedIfNotAuthoritative(dbBlocked) {
                self.handleBlockedUsersChanged(recomputePreviews: recomputePreviews)
            }
        }
    }

    private func handleBlockedUsersChanged(recomputePreviews: Bool) {
        let notify = { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .ermisBlockedUsersDidChange, object: self)
            }
        }
        guard recomputePreviews else {
            notify()
            return
        }
        write({ session in
            guard let context = session as? NSManagedObjectContext else { return }
            let request = NSFetchRequest<ChannelDTO>(entityName: ChannelDTO.entityName)
            request.predicate = NSPredicate(format: "typeRawValue != %@", ChannelType.messaging.rawValue)
            guard let channels = try? context.fetch(request) else { return }
            for channel in channels {
                let recomputed = MessageDTO.preview(for: channel.cid, context: context)
                if channel.previewMessage?.id != recomputed?.id {
                    channel.previewMessage = recomputed
                    if let previewDate = recomputed?.createdAt {
                        channel.lastMessageAt = previewDate
                    }
                }
            }
        }, completion: { _ in
            notify()
        })
    }

    /// Use this method to safely mutate the content of the database. This method is asynchronous.
    ///
    /// - Parameter actions: A block that performs the actual mutation.
    func write(_ actions: @escaping (DatabaseSession) throws -> Void, file: StaticString = #fileID, line: UInt = #line) {
        write(actions, completion: { _ in }, file: file, line: line)
    }

    // This 👆 overload shouldn't be needed, but when a default parameter for completion 👇 is used,
    // the compiler gets confused and incorrectly evaluates `write { /* changes */ }`.

    /// Use this method to safely mutate the content of the database. This method is asynchronous.
    ///
    /// - Parameters:
    ///   - actions: A block that performs the actual mutation.
    ///   - completion: Called when the changes are saved to the DB. If the changes can't be saved, called with an error.
    func write(_ actions: @escaping (DatabaseSession) throws -> Void, completion: @escaping (Error?) -> Void, file: StaticString = #fileID, line: UInt = #line) {
        let trace = MlsTransportTrace.DatabaseWrite(file: file, line: line, synchronous: false)
        writableContext.perform {
            trace.record(.admitted)
            log.debug("Starting a database session.", subsystems: .database)
            do {
                FetchCache.clear()
                try actions(self.writableContext)
                FetchCache.clear()
                trace.record(.modified)

                for object in self.writableContext.updatedObjects {
                    if object.changedValues().isEmpty {
                        self.writableContext.refresh(object, mergeChanges: true)
                    }
                }

                if self.writableContext.hasChanges {
//                    log.debug("Context has changes. Saving.", subsystems: .database)
                    try self.writableContext.save()
                } else {
//                    log.debug("Context has no changes. Skipping save.", subsystems: .database)
                }
                FetchCache.clear()

//                log.debug("Database session succesfully saved.", subsystems: .database)
                trace.record(.saved)
                completion(nil)

            } catch {
                log.error("Failed to save data to DB. Error: \(error)", subsystems: .database)
                FetchCache.clear()
                trace.record(.failed)
                completion(error)
            }
        }
    }

    /// Performs and durably saves a database mutation before returning.
    ///
    /// MLS application-message processing uses this boundary to persist plaintext before
    /// advancing the receiver ratchet in the separate OpenMLS SQLite provider.
    func writeAndWait(_ actions: (DatabaseSession) throws -> Void, file: StaticString = #fileID, line: UInt = #line) throws {
        let trace = MlsTransportTrace.DatabaseWrite(file: file, line: line, synchronous: true)
        var writeError: Error?
        writableContext.performAndWait {
            trace.record(.admitted)
            do {
                FetchCache.clear()
                try actions(writableContext)
                FetchCache.clear()
                trace.record(.modified)

                for object in writableContext.updatedObjects where object.changedValues().isEmpty {
                    writableContext.refresh(object, mergeChanges: true)
                }

                if writableContext.hasChanges {
                    try writableContext.save()
                }
                FetchCache.clear()
                trace.record(.saved)
            } catch {
                writableContext.rollback()
                FetchCache.clear()
                writeError = error
                trace.record(.failed)
            }
        }

        if let writeError {
            throw writeError
        }
    }

    /// Removes all data from the local storage.
    func removeAllData(completion: ((Error?) -> Void)? = nil) {
        /// Cleanup the current user cache for all manage object contexts.
        allContext.forEach { context in
            context.perform {
                context.invalidateCurrentUserCache()
            }
        }

        writableContext.performAndWait { [weak self] in
            guard let self else {
                completion?(nil)
                return
            }

            let entityNames = self.managedObjectModel.entities.compactMap(\.name)
            var deleteError: Error?

            // First, nullify the MessageDecryptDTO.message relationship so
            // batch-deleting MessageDTO won't leave dangling pointers.
            let decryptFetch = NSFetchRequest<MessageDecryptDTO>(entityName: MessageDecryptDTO.entityName)
            if let decrypts = try? self.writableContext.fetch(decryptFetch) {
                for decrypt in decrypts {
                    decrypt.message = nil
                }
            }

            for entityName in entityNames {
                // Preserve decrypted message cache so E2E messages remain readable after re-login
                guard entityName != MessageDecryptDTO.entityName else { continue }

                let deleteFetch = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
                let deleteRequest = NSBatchDeleteRequest(fetchRequest: deleteFetch)
                deleteRequest.resultType = .resultTypeObjectIDs
                do {
                    let result = try self.writableContext.execute(deleteRequest) as? NSBatchDeleteResult
                    // Merge batch delete changes into the context so in-memory objects
                    // are updated and relationship faults don't point to deleted rows.
                    if let objectIDs = result?.result as? [NSManagedObjectID], !objectIDs.isEmpty {
                        let changes: [AnyHashable: Any] = [NSDeletedObjectsKey: objectIDs]
                        NSManagedObjectContext.mergeChanges(fromRemoteContextSave: changes, into: self.allContext)
                    }
                } catch {
                    log.error("Batch delete request failed with error \(error)")
                    deleteError = error
                }
            }

            do {
                if self.writableContext.hasChanges {
                    try self.writableContext.save()
                }
            } catch {
                log.error("Save after batch delete failed with error \(error)")
                deleteError = error
            }

            self.writableContext.reset()
            completion?(deleteError)
        }
    }

    /// Set up listener to changes in the writable context and logs the changes.
    private func setupLoggerForDatabaseChanges() {
        loggerNotificationObserver = NotificationCenter.default
            .addObserver(
                forName: Notification.Name.NSManagedObjectContextDidSave,
                object: writableContext,
                queue: nil
            ) {
                log.debug("Data saved to DB: \(String(describing: $0.userInfo?.count))", subsystems: .database)
            }
    }

    /// Tries to load a persistent store.
    ///
    /// If loading or migration fails, preserve the store and report the failure.
    ///
    private func setupPersistentStore(completion: ((Error?) -> Void)? = nil) {
        loadPersistentStores { _, error in
            if let error = error {
                // A schema/load failure is not authority to destroy cached history or
                // account state. Keep the original disk store for recovery/compatible rollback.
                log.error("Persistent store setup failed; preserving the disk store")
                completion?(error)
            } else {
                completion?(nil)
            }
        }
    }

    /// Removes the loaded persistent store and tries to recreate it.
    func recreatePersistentStore(completion: ((Error?) -> Void)? = nil) {
        log.assert(
            persistentStoreDescriptions.count == 1,
            "DatabaseContainer always assumes 1 persistent store description. Existing descriptions: \(persistentStoreDescriptions)",
            subsystems: .database
        )

        guard let storeDescription = persistentStoreDescriptions.first else {
            completion?(ClientError("No persistent store descriptions available."))
            return
        }

        log.debug("Removing DB persistent store", subsystems: .database)

        // Remove all loaded persistent stores first
        do {
            try persistentStoreCoordinator.persistentStores.forEach { store in
                try persistentStoreCoordinator.remove(store)
            }
        } catch {
            completion?(error)
            return
        }

        log.debug("Removing DB file", subsystems: .database)

        // If the store was SQLite store, remove the actual DB file
        if storeDescription.type == NSSQLiteStoreType,
           let storeURL = storeDescription.url,
           storeURL.absoluteString.hasSuffix("/dev/null") == false {
            do {
                try persistentStoreCoordinator.destroyPersistentStore(at: storeURL, ofType: NSSQLiteStoreType, options: nil)
            } catch {
                completion?(error)
                return
            }
        }

        log.debug("Reloading persistent store", subsystems: .database)

        loadPersistentStores { _, error in
            if let error = error {
                log.error("Persistent store reload error: \(error)")
            } else {
                log.debug("Persistent store reloaded")
            }
            completion?(error)
        }
    }

    /// Iterates over all items and if the DTO conforms to `EphemeralValueContainers` calls `resetEphemeralValues()` on
    /// every object.
    func resetEphemeralValues() {
        writableContext.performAndWait {
            do {
                try self.managedObjectModel.entities.forEach { entityDescription in
                    guard let entityName = entityDescription.name else { return }
                    let fetchRequest: NSFetchRequest<NSFetchRequestResult> = NSFetchRequest(entityName: entityName)
                    let entities = try writableContext.fetch(fetchRequest) as? [EphemeralValuesContainer]
                    entities?.forEach { $0.resetEphemeralValues() }
                }
                FetchCache.clear()
                try writableContext.save()
                log.debug("Ephemeral values reset.", subsystems: .database)
            } catch {
                FetchCache.clear()
                log.error("Error resetting ephemeral values: \(error)", subsystems: .database)
            }
        }
    }
}

extension NSManagedObjectContext {
    /// Discards any changes on the passed object that are pending to be saved.
    func discardChanges(for object: NSManagedObject) {
        refresh(object, mergeChanges: false)
    }

    func discardCurrentChanges() {
        insertedObjects.forEach { discardChanges(for: $0) }
        updatedObjects.forEach { discardChanges(for: $0) }
        deletedObjects.forEach { discardChanges(for: $0) }
    }
}
