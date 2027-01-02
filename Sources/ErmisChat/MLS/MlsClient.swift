//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared
import open_mls_ios
import CryptoKit

struct MlsProcessedApplicationMessage {
    let plaintext: Data
    let payload: E2ePayload
    let aad: Data
    let epoch: UInt64
    let senderIndex: UInt32
    let resultingGroupEpoch: UInt64
}

struct MlsProcessedProtocolMetadata: Equatable {
    let messageEpoch: UInt64
    let senderIndex: UInt32
    let aad: Data
    let groupEpochBefore: UInt64
    let groupEpochAfter: UInt64
}

struct MlsRebootstrapCandidate {
    let providerPath: String
    let groupId: Data
    let epoch: UInt64
    let groupInfo: Data
    let ratchetTree: Data
    let welcome: Data?
}

struct MlsArchivedApplicationMessage {
    let plaintext: Data
    let payload: E2ePayload
    let aad: Data
    let epoch: UInt64
    let senderIndex: UInt32
    let senderGeneration: UInt32
    let ownMessage: Bool
}

enum MlsProcessedProtocolMessage: Equatable {
    case proposal(MlsProcessedProtocolMetadata)
    case commit(MlsProcessedProtocolMetadata)

    var metadata: MlsProcessedProtocolMetadata {
        switch self {
        case .proposal(let metadata), .commit(let metadata):
            return metadata
        }
    }
}

public class MlsClient {
    public static let deviceIdKey = MlsDeviceIdStore.deviceIdKey
    public static let cursorKey = "ermis_e2e_sync_cursor"
    /// Standardized 30-day KeyPackage lifetime default aligned with OpenMLS Wave 0 (`B09`, KP Health v2).
    public static let defaultKeyPackageLifetimeSeconds: UInt64 = 2_592_000

    var archiveCaptureHandler: ((String, UInt64, Group, String) -> Void)?
    private var archiveScopesByGroupId: [Data: (String, UInt64)] = [:]
    private var groupEpochCache: [String: UInt64] = [:]
    private let providerStateLock = NSRecursiveLock()

    private func recordGroupEpoch(cid: String, epoch: UInt64) {
        providerStateLock.lock()
        groupEpochCache[cid] = epoch
        providerStateLock.unlock()
    }

    private func invalidateGroupEpoch(cid: String) {
        providerStateLock.lock()
        groupEpochCache.removeValue(forKey: cid)
        providerStateLock.unlock()
    }
    private func captureArchive(_ group: Group, role: String = "primary") {
        providerStateLock.lock()
        let scope = archiveScopesByGroupId[group.groupId()]
        providerStateLock.unlock()
        guard let scope else { return }
        archiveCaptureHandler?(scope.0, scope.1, group, role)
    }

    var provider: Provider?
    var identity: Identity?
    var userId: UserId?
    var hasSetup: Bool = false
    let userDefaults: UserDefaults
    let deviceIdStore: MlsDeviceIdStore
    private let storageFolderURL: URL?
    private let legacyStorageFolderURLs: [URL]
    private let importLegacyStorage: Bool
    private let storageIsolationAvailable: Bool
    let allowExpiredJoinTreeLeaves: Bool
    private var providerDatabaseURL: URL?
    private var receiveCheckpointStore: MlsReceiveCheckpointStore?
    private var lkgBackupStore: MlsLkgBackupStore?
    private var lkgOwnerFence: MlsLkgOwnerFence?
    private let installationSetupLock = NSRecursiveLock()
    private var providerScopeLeases: [MlsProviderScopeLease] = []
    var deviceBindingDidChange: (() -> Void)?
    var syncStartupTelemetry: SyncStartupTelemetry?

    /// Read-only check indicating whether a persisted MLS SQLite database already exists for `userId`.
    func hasExistingDatabase(for userId: String) -> Bool {
        guard let storageRoot = storageFolderURL ?? Self.defaultStorageFolderURL() else {
            return false
        }
        let namespace = Self.storageNamespace(for: userId)
        let dbName = "ermis_mls_" + namespace + ".db"
        let destinationURL = storageRoot
            .appendingPathComponent("mls", isDirectory: true)
            .appendingPathComponent(dbName)
        return FileManager.default.fileExists(atPath: destinationURL.path)
    }

    func membershipMutationStore() throws -> MlsMembershipMutationStore {
        guard userId != nil, let providerDatabaseURL else { throw ClientError.MlsNoProviderError() }
        return MlsMembershipMutationStore(root: providerDatabaseURL.appendingPathExtension("member-mutations"))
    }
    func sendIntentStore() throws -> MlsSendIntentStore {
        guard hasSetup, let providerDatabaseURL else { throw ClientError.MlsNoProviderError() }
        return try MlsSendIntentStore(url: providerDatabaseURL)
    }

    func captionEditIntentStore() throws -> MlsSendIntentStore {
        guard hasSetup, let providerDatabaseURL else { throw ClientError.MlsNoProviderError() }
        return try MlsSendIntentStore(url: providerDatabaseURL.appendingPathExtension("caption-edits"))
    }

    func outgoingIntentStore(_ intent: MlsSendIntent) throws -> MlsSendIntentStore {
        try intent.editMessageId == nil ? sendIntentStore() : captionEditIntentStore()
    }

    func sendIntentOwner() throws -> String {
        assertMutationExecutor()
        guard hasSetup, let provider, let identity, let userId, let device = currentDeviceId else {
            throw ClientError.MlsNoIdentityError()
        }
        let input = try JSONEncoder().encode([userId, device, identity.signaturePublicKey().base64EncodedString(),
                                             try provider.keyPackageUploadProviderId()])
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    /// Capture only public native binding. No group handle survives the native prepare boundary.
    func applicationSendBinding(cid: String) throws -> (UInt64, Data, String) {
        assertMutationExecutor()
        let marker = loadGenerationMarker(cid: cid)
        guard loadPendingGenerationJoin(cid: cid) == nil else { throw ClientError.Unexpected("mls_join_outcome_pending") }
        let context = try generationContext(for: marker)
        let group = try loadGroup(with: cid)
        guard group.isOperational(), !group.hasPendingCommit() else { throw ClientError.Unexpected("mls_group_not_ready") }
        return (marker?.generation ?? 0, group.groupId(), try context.provider.keyPackageUploadProviderId())
    }

    func prepareApplicationSend(_ intent: MlsSendIntent) throws -> ApplicationSendArtifact {
        assertMutationExecutor()
        guard try sendIntentOwner() == intent.owner, intent.phase == .unsealed else { throw MlsSendIntentError.conflict }
        let marker = loadGenerationMarker(cid: intent.cid)
        guard (marker?.generation ?? 0) == intent.generation,
              loadPendingGenerationJoin(cid: intent.cid) == nil else { throw MlsSendIntentError.conflict }
        let context = try generationContext(for: marker)
        guard try context.provider.keyPackageUploadProviderId() == intent.providerId else { throw MlsSendIntentError.conflict }
        receiveCheckpointStore?.invalidateForOutbound(cid: intent.cid, groupId: intent.groupId)
        // The native primitive loads a transaction-local group, commits ratchet+cipher together,
        // and releases it. Never save a previously loaded handle after this call.
        return try context.identity.prepareApplicationSend(provider: context.provider,
            operationId: intent.uuid, scope: intent.scope, expectedProviderId: intent.providerId,
            groupId: intent.groupId, plaintext: intent.payload, aad: intent.aad)
    }

    func recoverApplicationSend(_ intent: MlsSendIntent) throws -> ApplicationSendArtifact? {
        assertMutationExecutor()
        guard try sendIntentOwner() == intent.owner else { throw MlsSendIntentError.conflict }
        let marker = loadGenerationMarker(cid: intent.cid)
        guard (marker?.generation ?? 0) == intent.generation else { throw MlsSendIntentError.conflict }
        let context = try generationContext(for: marker)
        guard try context.provider.keyPackageUploadProviderId() == intent.providerId else { throw MlsSendIntentError.conflict }
        return try context.identity.recoverApplicationSend(provider: context.provider, operationId: intent.uuid, scope: intent.scope)
    }

    func retireApplicationSend(_ intent: MlsSendIntent) throws {
        assertMutationExecutor()
        guard intent.phase == .accepted || intent.phase == .canceled,
              try sendIntentOwner() == intent.owner, let ciphertext = intent.ciphertext else { throw MlsSendIntentError.terminal }
        // Canonical acceptance may arrive after the active generation advanced. Retiring an
        // immutable artifact only touches its own journal/tombstone, never the active ratchet.
        // A legacy/root artifact remains retireable after a later selected provider replaces
        // its scope. Match the immutable provider binding before consulting mutable markers.
        if let provider, let identity,
           try provider.keyPackageUploadProviderId() == intent.providerId {
            try identity.retireApplicationSend(provider: provider, operationId: intent.uuid,
                scope: intent.scope, ciphertextHash: Data(SHA256.hash(data: ciphertext)))
            return
        }
        let marker = loadGenerationMarker(cid: intent.cid, generation: intent.generation)
        // Generation zero is also allowed to select an isolated External Join provider.
        // Only an unmarked legacy generation-zero scope may use the root provider.
        guard (marker == nil && intent.generation == 0) ||
                (marker?.generation == intent.generation && marker?.groupId == intent.groupId) else {
            throw MlsSendIntentError.conflict
        }
        let context = try generationContext(for: marker)
        guard try context.provider.keyPackageUploadProviderId() == intent.providerId else { throw MlsSendIntentError.conflict }
        try context.identity.retireApplicationSend(provider: context.provider, operationId: intent.uuid,
            scope: intent.scope, ciphertextHash: Data(SHA256.hash(data: ciphertext)))
    }

    func recoveryControlStore() throws -> MlsRecoveryControlStore {
        guard hasSetup, let providerDatabaseURL else { throw ClientError.MlsNoProviderError() }
        return try MlsRecoveryControlStore(url: providerDatabaseURL)
    }

    private var providerDatabaseCleanupURLs: [URL] = []
    private var currentProviderMigrationMarkerKey: String?
    private var mutationExecutorAssertion: (() -> Void)?
    private var generationProviders: [String: Provider] = [:]
    private var generationIdentities: [String: Identity] = [:]
    private var providerContextByGroupId: [Data: String] = [:]
    private var externalJoinCandidateContexts: [String: (group: Group, provider: Provider, identity: Identity)] = [:]
    private let generationMarkerPrefix = "ermis_mls_generation_v1:"
    private let historicalGenerationMarkerPrefix = "ermis_mls_generation_history_v1:"
    private let recoveryCheckpointLock = NSRecursiveLock()
    private let pendingGenerationJoinPrefix = "ermis_mls_generation_join_v1:"

    private struct LegacyWelcomeActivation: Codable, Equatable {
        let deviceId: String
        let retired: GroupGenerationMarker
        let epoch: UInt64
        let welcomeDigest: Data
    }

    struct GroupGenerationMarker: Codable, Equatable {
        let cid: String
        let generation: UInt64
        let groupId: Data?
        let epoch: UInt64
        let status: String
        let operationId: String?
        let providerPath: String?
        var externalJoinBody: Data? = nil
        var candidateBaseMarker: Data? = nil
        var candidateBaseEpoch: UInt64? = nil
        var candidateFenceVersion: Int? = nil
        var isResync: Bool? = nil
        var removedOwnLeafIndex: UInt32? = nil

        init(
            cid: String,
            generation: UInt64,
            groupId: Data?,
            epoch: UInt64,
            status: String,
            operationId: String?,
            providerPath: String? = nil,
            isResync: Bool? = nil,
            removedOwnLeafIndex: UInt32? = nil
        ) {
            self.cid = cid
            self.generation = generation
            self.groupId = groupId
            self.epoch = epoch
            self.status = status
            self.operationId = operationId
            self.providerPath = providerPath
            self.isResync = isResync
            self.removedOwnLeafIndex = removedOwnLeafIndex
        }
    }

    /// Returns the device ID for the current userId, or nil if not available.
    var currentDeviceId: String? {
        guard let userId else { return nil }
        return deviceIdStore.canonicalDeviceId(for: userId, createIfNeeded: false)
    }

    private let storageScopeConfig: MlsStorageScopeConfig?

    init(
        storageFolderURL: URL? = nil,
        legacyStorageFolderURLs: [URL] = [],
        applicationGroupIdentifier: String? = nil,
        deviceIdStore: MlsDeviceIdStore? = nil,
        userDefaults: UserDefaults? = nil,
        importLegacyStorage: Bool = true,
        storageIsolationAvailable: Bool = true,
        allowExpiredJoinTreeLeaves: Bool = true,
        storageScopeConfig: MlsStorageScopeConfig? = nil,
        legacyDefaultsForMigration: UserDefaults? = nil
    ) {
        self.storageFolderURL = storageFolderURL
        self.legacyStorageFolderURLs = legacyStorageFolderURLs
        self.importLegacyStorage = importLegacyStorage
        self.storageIsolationAvailable = storageIsolationAvailable
        self.allowExpiredJoinTreeLeaves = allowExpiredJoinTreeLeaves
        self.storageScopeConfig = storageScopeConfig
        self.userDefaults = userDefaults
            ?? applicationGroupIdentifier.flatMap(UserDefaults.init(suiteName:))
            ?? .standard
        self.deviceIdStore = deviceIdStore ?? MlsDeviceIdStore(defaults: self.userDefaults)
        if importLegacyStorage && self.userDefaults !== UserDefaults.standard {
            if let legacySource = legacyDefaultsForMigration, legacySource !== self.userDefaults {
                Self.migrateLegacyDefaultsIfNeeded(from: legacySource, to: self.userDefaults)
            }
            Self.migrateLegacyDefaultsIfNeeded(from: UserDefaults.standard, to: self.userDefaults)
        }
        initLogger()
    }

    public func reset() throws {
        installationSetupLock.lock()
        defer { installationSetupLock.unlock() }
        provider = nil
        identity = nil
        userId = nil
        hasSetup = false
        providerDatabaseURL = nil
        receiveCheckpointStore?.close()
        receiveCheckpointStore = nil
        lkgBackupStore = nil
        lkgOwnerFence = nil
        providerDatabaseCleanupURLs = []
        currentProviderMigrationMarkerKey = nil
        providerStateLock.lock()
        generationProviders = [:]
        generationIdentities = [:]
        providerContextByGroupId = [:]
        externalJoinCandidateContexts = [:]
        archiveScopesByGroupId = [:]
        groupEpochCache = [:]
        providerStateLock.unlock()
        providerScopeLeases = []
    }

    public func setup(with userId: String) throws {
        installationSetupLock.lock()
        defer { installationSetupLock.unlock() }
        guard storageIsolationAvailable else { throw ClientError.Unexpected("mls_storage_namespace_unavailable") }
        if hasSetup {
            guard self.userId == userId else { throw ClientError.Unexpected("mls_owner_replacement_requires_stop") }
            guard provider != nil, identity != nil, currentDeviceId != nil else {
                throw ClientError.Unexpected("mls_owner_storage_unavailable")
            }
            return
        }
        let initSpan = syncStartupTelemetry?.beginStartupPhase(.wasmOrNativeInit)
        defer { initSpan?.end() }
        // Incomplete initialization must never publish or keep a second provider owner.
        var setupCompleted = false
        defer {
            if !setupCompleted {
                provider = nil
                identity = nil
                self.userId = nil
                providerDatabaseURL = nil
                providerStateLock.lock()
                generationProviders = [:]
                generationIdentities = [:]
                providerContextByGroupId = [:]
                externalJoinCandidateContexts = [:]
                archiveScopesByGroupId = [:]
                providerStateLock.unlock()
                providerScopeLeases = []
                hasSetup = false
            }
        }
        // Releasing these references closes the SQLite provider before any cross-directory copy.
        provider = nil
        identity = nil
        hasSetup = false
        providerDatabaseURL = nil
        receiveCheckpointStore?.close()
        receiveCheckpointStore = nil
        lkgBackupStore = nil
        lkgOwnerFence = nil
        providerDatabaseCleanupURLs = []
        currentProviderMigrationMarkerKey = nil
        providerStateLock.lock()
        generationProviders = [:]
        generationIdentities = [:]
        providerContextByGroupId = [:]
        externalJoinCandidateContexts = [:]
        archiveScopesByGroupId = [:]
        groupEpochCache = [:]
        providerStateLock.unlock()

        self.userId = userId
        guard let storageRoot = storageFolderURL ?? Self.defaultStorageFolderURL() else {
            throw CocoaError(.fileNoSuchFile)
        }
        if let scopeConfig = storageScopeConfig {
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            try MlsStorageScope.validateOrStampDirectory(
                storageRoot,
                config: scopeConfig,
                adoptedFromLegacy: false
            )
        }

        let namespace = Self.storageNamespace(for: userId)
        let dbName = "ermis_mls_" + namespace + ".db"
        let destinationURL = storageRoot
            .appendingPathComponent("mls", isDirectory: true)
            .appendingPathComponent(dbName)
        let documentDirectory = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first
        var legacyRoots = legacyStorageFolderURLs
        if importLegacyStorage, let documentDirectory {
            legacyRoots.append(documentDirectory)
        }
        let legacyCandidates = importLegacyStorage ? Self.legacyProviderCandidates(
            roots: legacyRoots,
            userId: userId,
            dbName: dbName,
            documentDirectory: documentDirectory
        ) : []
        // Claim destination and every existing migration input before verifier/copy opens it.
        // Sorted canonical paths avoid lock-order inversion. Nonblocking acquisition never
        // waits for an extension while holding this owner, and cannot steal a live lease.
        let leaseURLs = Self.uniqueURLs([destinationURL] + legacyCandidates.filter {
            FileManager.default.fileExists(atPath: $0.path)
        }).map { $0.standardizedFileURL.resolvingSymlinksInPath() }.sorted { $0.path < $1.path }
        var leases: [MlsProviderScopeLease] = []
        for url in leaseURLs {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            leases.append(try MlsProviderScopeLease(databaseURL: url))
        }
        providerScopeLeases = leases
        let markerKey = Self.providerMigrationMarkerKey(
            namespace: namespace,
            destinationURL: destinationURL
        )
        // Earlier iOS builds hashed the whole URL before SQLite created it. Foundation
        // can resolve a different spelling after creation; retain that marker authority
        // for this exact destination while converging on the stable parent namespace.
        if Self.legacyProviderMigrationMarkerKeys(namespace: namespace, destinationURL: destinationURL)
            .contains(where: { userDefaults.bool(forKey: $0) }) {
            userDefaults.set(true, forKey: markerKey)
        }
        let destinationExistedBeforeMigration = FileManager.default.fileExists(atPath: destinationURL.path)
        let adoptedLegacySource = (!destinationExistedBeforeMigration && importLegacyStorage)
            ? legacyCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
            : nil
        let migrator = MlsProviderStoreMigrator(defaults: userDefaults)
        let resolvedURL = try migrator.resolveDatabaseURL(
            legacyCandidates: legacyCandidates,
            destinationURL: destinationURL,
            markerKey: markerKey
        )
        if resolvedURL.standardizedFileURL != destinationURL.standardizedFileURL {
            log.warning(
                "MLS provider migration did not complete; continuing with verified legacy store"
            )
        } else if let legacySource = adoptedLegacySource {
            if let scopeConfig = storageScopeConfig {
                try? MlsStorageScope.writeMetaAtomic(
                    MlsStorageScope.buildScopeMeta(scopeConfig, adoptedFromLegacy: true),
                    to: storageRoot.appendingPathComponent(MlsStorageScope.metaFileName)
                )
            }
            let legacyCheckpointsURL = legacySource
                .deletingPathExtension()
                .appendingPathExtension("receive-checkpoints.sqlite")
            let destCheckpointsURL = destinationURL
                .deletingPathExtension()
                .appendingPathExtension("receive-checkpoints.sqlite")
            if FileManager.default.fileExists(atPath: legacyCheckpointsURL.path),
               !FileManager.default.fileExists(atPath: destCheckpointsURL.path) {
                try? MlsStorageScope.copySqliteTripleAtomically(
                    from: legacyCheckpointsURL,
                    to: destCheckpointsURL
                )
            }
        }

        let provider = try Provider.newWithPath(dbPath: resolvedURL.path)
        let persistedIdentity = try provider.loadIdentity()
        if let identityBytes = persistedIdentity {
            self.identity = try Identity.fromBytes(provider: provider, data: identityBytes)
        } else {
            // A durable installation binding proves this provider already owned a signer.
            // Missing identity is corruption/unavailable private state, never a fresh install.
            // Check before native key generation or storeIdentity can change its bytes.
            guard try MlsInstallationBindingStore(url: resolvedURL).load() == nil else {
                throw ClientError.Unexpected("mls_bound_provider_identity_missing")
            }
            let identity = try Identity(provider: provider, userId: userId)
            self.identity = identity
            let identityBytes = try identity.toBytes()
            try provider.storeIdentity(userId: userId, identityBytes: identityBytes)
        }
        guard let identity = self.identity, identity.userId() == userId else { throw ClientError.MlsNoIdentityError() }
        try reconcileInstallationBinding(providerURL: resolvedURL, userId: userId,
                                         identity: identity, createdIdentity: persistedIdentity == nil)
        try migrator.protectResolvedStore(at: resolvedURL)
        if resolvedURL.standardizedFileURL == destinationURL.standardizedFileURL {
            // Fresh installs have no legacy store to migrate, but still need an authoritative
            // marker after the new provider has opened and its identity is durable. This prevents
            // a later stale legacy file from replacing a valid Application Support store.
            userDefaults.set(true, forKey: markerKey)
        }

        self.provider = provider
        providerDatabaseURL = resolvedURL
        receiveCheckpointStore?.close()
        receiveCheckpointStore = try? MlsReceiveCheckpointStore(
            databaseURL: resolvedURL.deletingPathExtension().appendingPathExtension("receive-checkpoints.sqlite")
        )
        let signerSha = SHA256.hash(data: identity.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        let deviceId = currentDeviceId ?? ""
        let providerScopeSha = MlsLkgBackupStore.sha256Hex(Data(resolvedURL.standardizedFileURL.path.utf8))
        let ownerFence = MlsLkgOwnerFence(
            userId: userId,
            deviceId: deviceId,
            signerPubKeySha256: signerSha,
            backendOrigin: storageScopeConfig?.normalizedOrigin ?? "local-provider",
            providerScope: providerScopeSha
        )
        lkgOwnerFence = ownerFence
        lkgBackupStore = MlsLkgBackupStore(
            directoryURL: resolvedURL.deletingLastPathComponent().appendingPathComponent("lkg-backups", isDirectory: true),
            owner: ownerFence
        )
        providerDatabaseCleanupURLs = Self.uniqueURLs(
            [resolvedURL, destinationURL] + legacyCandidates
        )
        currentProviderMigrationMarkerKey = markerKey
        hasSetup = true
        setupCompleted = true
    }

    /// The binding shares the provider's SQLite file and survives preference loss.
    private func reconcileInstallationBinding(providerURL: URL, userId: String,
                                               identity: Identity, createdIdentity: Bool) throws {
        let store = try MlsInstallationBindingStore(url: providerURL)
        let signer = SHA256.hash(data: identity.signaturePublicKey()).map { String(format: "%02x", $0) }.joined()
        if let binding = try store.load() {
            guard binding.userId == userId, binding.signerSha256 == signer, !createdIdentity else {
                throw ClientError.Unexpected("mls_provider_binding_mismatch")
            }
            try deviceIdStore.restoreProviderDeviceId(binding.deviceId, for: userId)
            return
        }
        let deviceId: String
        if createdIdentity {
            // Keychain may have survived uninstall while its provider did not.
            deviceId = "ios-" + UUID().uuidString
        } else {
            guard let existing = deviceIdStore.canonicalDeviceId(for: userId) else {
                throw ClientError.Unexpected("mls_device_binding_unavailable")
            }
            deviceId = existing
        }
        let stored = try store.reserve(MlsInstallationBinding(userId: userId, deviceId: deviceId, signerSha256: signer))
        guard stored.userId == userId, stored.signerSha256 == signer else {
            throw ClientError.Unexpected("mls_provider_binding_mismatch")
        }
        try deviceIdStore.restoreProviderDeviceId(stored.deviceId, for: userId)
    }

    func purgeCurrentUserData() throws {
        assertMutationExecutor()
        guard let currentUserId = userId else { return }
        let namespace = Self.storageNamespace(for: currentUserId)
        let markerPrefixes = [generationMarkerPrefix, pendingGenerationJoinPrefix]
            .map { $0 + namespace + ":" }
            + ["ermis_mls_rebootstrap_checkpoint_v1:" + namespace + ":"]
        let markerKeys = userDefaults.dictionaryRepresentation().keys.filter { key in
            markerPrefixes.contains { key.hasPrefix($0) }
        }
        // Explicit purge also covers durable records after the preferences cache was lost.
        let recoveryDirectory = try recoveryCheckpointURL(key: "purge").deletingLastPathComponent()
        let recoveryFiles = FileManager.default.fileExists(atPath: recoveryDirectory.path)
            ? try FileManager.default.contentsOfDirectory(at: recoveryDirectory, includingPropertiesForKeys: nil) : []
        let recoveryData = try recoveryFiles.map { try Data(contentsOf: $0) }
        let markerData = markerKeys.compactMap { userDefaults.data(forKey: $0) } + recoveryData
        let generationDatabaseURLs = markerData.compactMap { data -> URL? in
            let markerPath = (try? JSONDecoder().decode(
                GroupGenerationMarker.self,
                from: data
            ))?.providerPath
            let checkpointPath = (try? JSONSerialization.jsonObject(with: data))
                .flatMap { $0 as? [String: Any] }?["providerPath"] as? String
            guard let providerPath = markerPath ?? checkpointPath else { return nil }
            return URL(fileURLWithPath: providerPath)
        }
        let baseDatabaseURLs = providerDatabaseCleanupURLs.isEmpty
            ? [providerDatabaseURL].compactMap { $0 }
            : providerDatabaseCleanupURLs
        let databaseURLs = Self.uniqueURLs(baseDatabaseURLs + generationDatabaseURLs)
        let migrationMarkerKey = currentProviderMigrationMarkerKey
        if let provider {
            try provider.deleteAllGroups()
            try provider.deleteIdentity()
        }
        provider = nil
        identity = nil
        userId = nil
        hasSetup = false
        providerDatabaseURL = nil
        receiveCheckpointStore?.close()
        receiveCheckpointStore = nil
        lkgBackupStore = nil
        lkgOwnerFence = nil
        providerDatabaseCleanupURLs = []
        currentProviderMigrationMarkerKey = nil
        providerStateLock.lock()
        generationProviders = [:]
        generationIdentities = [:]
        providerContextByGroupId = [:]
        externalJoinCandidateContexts = [:]
        archiveScopesByGroupId = [:]
        groupEpochCache = [:]
        providerStateLock.unlock()

        for databaseURL in databaseURLs {
            for suffix in ["", "-wal", "-shm"] {
                let url = URL(fileURLWithPath: databaseURL.path + suffix)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
        if FileManager.default.fileExists(atPath: recoveryDirectory.path) {
            try FileManager.default.removeItem(at: recoveryDirectory)
        }
        deviceIdStore.removeUser(currentUserId)
        removeUserScopedDefault(forKey: Self.cursorKey, userId: currentUserId)
        markerKeys.forEach(userDefaults.removeObject(forKey:))
        if let migrationMarkerKey {
            userDefaults.removeObject(forKey: migrationMarkerKey)
        }
        // Explicit purge must retire old path-spelling aliases as well; otherwise a
        // legacy authority bit could be imported into a newly created private scope.
        for url in baseDatabaseURLs {
            let keys = [Self.providerMigrationMarkerKey(namespace: namespace, destinationURL: url)]
                + Self.legacyProviderMigrationMarkerKeys(namespace: namespace, destinationURL: url)
            keys.forEach(userDefaults.removeObject(forKey:))
        }
        providerScopeLeases = []
    }

    /// Installs the repository-owned runtime guard after dependency construction. Direct
    /// `MlsClient` tests remain possible when no guard is installed; production group mutations
    /// assert in debug builds unless they are running on `MlsMutationExecutor`.
    func installMutationExecutorAssertion(_ assertion: @escaping () -> Void) {
        mutationExecutorAssertion = assertion
    }

    private func assertMutationExecutor() {
        mutationExecutorAssertion?()
    }

    private func removeUserScopedDefault(forKey key: String, userId: String) {
        var values = userDefaults.dictionary(forKey: key) ?? [:]
        values.removeValue(forKey: userId)
        userDefaults.set(values, forKey: key)
    }

    private static func storageNamespace(for userId: String) -> String {
        SHA256.hash(data: Data(userId.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func providerMigrationMarkerKey(namespace: String, destinationURL: URL) -> String {
        // Canonicalize the parent, whose directory is created before this key is read.
        // Resolving the complete URL is existence-dependent on physical iOS.
        let stableDestination = destinationURL.deletingLastPathComponent()
            .standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(destinationURL.lastPathComponent)
        return "ermis_mls_provider_migration_v1_\(namespace)_\(storageNamespace(for: stableDestination.path))"
    }

    private static func legacyProviderMigrationMarkerKeys(namespace: String, destinationURL: URL) -> [String] {
        [destinationURL.path, destinationURL.standardizedFileURL.path].map {
            "ermis_mls_provider_migration_v1_\(namespace)_\(storageNamespace(for: $0))"
        }
    }

    private static func defaultStorageFolderURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("network.ermis.ermisChat", isDirectory: true)
    }

    private static func legacyProviderCandidates(
        roots: [URL],
        userId: String,
        dbName: String,
        documentDirectory: URL?
    ) -> [URL] {
        var candidates = roots.map {
            $0.appendingPathComponent("mls", isDirectory: true)
                .appendingPathComponent(dbName)
        }
        if let documentDirectory {
            candidates.append(
                documentDirectory.appendingPathComponent("ermis_mls_" + userId + ".db")
            )
        }
        return uniqueURLs(candidates)
    }

    private static func uniqueURLs(_ urls: [URL]) -> [URL] {
        var paths = Set<String>()
        return urls.filter { paths.insert($0.standardizedFileURL.path).inserted }
    }

    private static func migrateLegacyDefaultsIfNeeded(from source: UserDefaults = .standard, to destination: UserDefaults) {
        let fixedKeys = [deviceIdKey, cursorKey, "ermis_mls_login_time", "ermis_e2e_removed_cursor"]
        for key in fixedKeys where destination.object(forKey: key) == nil {
            if let value = source.object(forKey: key) {
                destination.set(value, forKey: key)
            }
        }
        let markerPrefixes = [
            "ermis_mls_generation_v1:",
            "ermis_mls_generation_history_v1:",
            "ermis_mls_generation_join_v1:",
            "ermis_mls_rebootstrap_checkpoint_v1:",
            "ermis_mls_legacy_welcome_activation_v1:"
        ]
        for (key, value) in source.dictionaryRepresentation()
            where markerPrefixes.contains(where: { key.hasPrefix($0) }) && destination.object(forKey: key) == nil {
            destination.set(value, forKey: key)
        }
    }
    
    func getChannelId(projectId: String, userIds: [String]) -> String {
        hashChannelId(projectId: projectId, userIds: userIds)
    }

    func createGroup(with cid: String) throws -> Group {
        assertMutationExecutor()
        guard let provider else {
            throw ClientError.MlsNoProviderError()
        }
        guard let identity else {
            throw ClientError.MlsNoIdentityError()
        }

        let group = try Group.createWithCid(provider: provider, founder: identity, cid: cid)
        providerStateLock.lock()
        archiveScopesByGroupId[group.groupId()] = (cid, 0)
        providerStateLock.unlock()
        return group
    }

    private func generationContext(
        for marker: GroupGenerationMarker?
    ) throws -> (provider: Provider, identity: Identity) {
        providerStateLock.lock()
        defer { providerStateLock.unlock() }
        guard let providerPath = marker?.providerPath else {
            guard let provider else { throw ClientError.MlsNoProviderError() }
            guard let identity else { throw ClientError.MlsNoIdentityError() }
            return (provider, identity)
        }
        if let provider = generationProviders[providerPath],
           let identity = generationIdentities[providerPath] {
            return (provider, identity)
        }
        let provider = try Provider.newWithPath(dbPath: providerPath)
        guard let identityBytes = try provider.loadIdentity() else {
            throw ClientError.MlsNoIdentityError()
        }
        let identity = try Identity.fromBytes(provider: provider, data: identityBytes)
        generationProviders[providerPath] = provider
        generationIdentities[providerPath] = identity
        return (provider, identity)
    }

    private func generationProvider(for marker: GroupGenerationMarker?) throws -> Provider {
        providerStateLock.lock()
        defer { providerStateLock.unlock() }
        guard let providerPath = marker?.providerPath else {
            guard let provider else { throw ClientError.MlsNoProviderError() }
            return provider
        }
        if let provider = generationProviders[providerPath] {
            return provider
        }
        let provider = try Provider.newWithPath(dbPath: providerPath)
        generationProviders[providerPath] = provider
        return provider
    }

    private func generationContext(for group: Group) throws -> (provider: Provider, identity: Identity) {
        providerStateLock.lock()
        defer { providerStateLock.unlock() }
        if let context = externalJoinCandidateContexts.values.first(where: { $0.group === group }) { return (context.provider, context.identity) }
        if let providerPath = providerContextByGroupId[group.groupId()] {
            return try generationContext(
                for: GroupGenerationMarker(
                    cid: "",
                    generation: 1,
                    groupId: group.groupId(),
                    epoch: group.epoch(),
                    status: "active",
                    operationId: nil,
                    providerPath: providerPath
                )
            )
        }
        return try generationContext(for: nil)
    }

    private func generationProvider(for group: Group) throws -> Provider {
        providerStateLock.lock()
        defer { providerStateLock.unlock() }
        if let context = externalJoinCandidateContexts.values.first(where: { $0.group === group }) { return context.provider }
        if let providerPath = providerContextByGroupId[group.groupId()] {
            return try generationProvider(
                for: GroupGenerationMarker(
                    cid: "",
                    generation: 1,
                    groupId: group.groupId(),
                    epoch: group.epoch(),
                    status: "active",
                    operationId: nil,
                    providerPath: providerPath
                )
            )
        }
        return try generationProvider(for: nil)
    }

    private func activeProviderPath(for group: Group, cid: String) -> String? {
        providerStateLock.lock()
        let cachedPath = providerContextByGroupId[group.groupId()]
        providerStateLock.unlock()
        if let cachedPath {
            return cachedPath
        }
        if let path = loadGenerationMarker(cid: cid)?.providerPath {
            return path
        }
        return providerDatabaseURL?.path
    }

    private func activeProviderPath(for cid: String) -> String? {
        if let path = loadGenerationMarker(cid: cid)?.providerPath {
            return path
        }
        return providerDatabaseURL?.path
    }

    internal var primaryProviderForTesting: Provider? {
        provider
    }

    private func liveProvider(forPath path: String) -> Provider? {
        if path == providerDatabaseURL?.path {
            return provider
        }
        providerStateLock.lock()
        if let existing = generationProviders[path] {
            providerStateLock.unlock()
            return existing
        }
        providerStateLock.unlock()
        guard FileManager.default.fileExists(atPath: path),
              let opened = try? Provider.newWithPath(dbPath: path) else {
            return nil
        }
        providerStateLock.lock()
        if let existing = generationProviders[path] {
            providerStateLock.unlock()
            return existing
        }
        generationProviders[path] = opened
        providerStateLock.unlock()
        return opened
    }

    @discardableResult
    func captureReceiveCheckpoint(cid: String, group: Group) -> Bool {
        guard let store = receiveCheckpointStore,
              let path = activeProviderPath(for: group, cid: cid),
              let activeProvider = (try? generationProvider(for: group)) ?? liveProvider(forPath: path) else {
            return false
        }
        return store.capture(
            cid: cid,
            groupId: group.groupId(),
            provider: activeProvider,
            providerPath: path,
            epoch: group.epoch()
        )
    }

    func commitReceiveCheckpoint(cid: String) {
        receiveCheckpointStore?.commit(cid: cid)
    }

    @discardableResult
    func rollbackReceiveCheckpointIfSafe(cid: String, group: Group) -> Bool {
        guard let store = receiveCheckpointStore,
              let path = activeProviderPath(for: group, cid: cid) else { return false }
        let rolledBack = store.rollbackIfSafe(
            cid: cid,
            expectedGroupId: group.groupId(),
            expectedProviderPath: path,
            resolveProvider: { [weak self] targetPath in
                self?.liveProvider(forPath: targetPath)
            }
        )
        if rolledBack { invalidateGroupEpoch(cid: cid) }
        return rolledBack
    }

    @discardableResult
    func recoverPendingReceiveCheckpoint(cid: String) -> Bool {
        guard let store = receiveCheckpointStore,
              let pending = store.pendingCheckpoint(cid: cid),
              let activePath = activeProviderPath(for: cid) else { return false }
        let rolledBack = store.rollbackIfSafe(
            cid: cid,
            expectedGroupId: pending.groupId,
            expectedProviderPath: activePath,
            resolveProvider: { [weak self] targetPath in
                self?.liveProvider(forPath: targetPath)
            }
        )
        if rolledBack { invalidateGroupEpoch(cid: cid) }
        if rolledBack {
            log.warning(
                "mls_receive_checkpoint stage=crash_recovery rolled_back=true epoch=\(pending.epoch)",
                subsystems: .mls
            )
        }
        return rolledBack
    }

    func currentReceiveOutboundFence(cid: String, groupId: Data? = nil) -> Int64 {
        receiveCheckpointStore?.currentOutboundFence(cid: cid, groupId: groupId) ?? 0
    }

    func invalidateReceiveCheckpointForOutbound(cid: String, groupId: Data? = nil) {
        receiveCheckpointStore?.invalidateForOutbound(cid: cid, groupId: groupId)
    }

    @discardableResult
    func captureVerifiedLkgBackup(
        cid: String,
        group: Group,
        cursor: MlsLkgCursorSnapshot?,
        trigger: String
    ) -> Bool {
        guard let store = lkgBackupStore,
              let checkpointStore = receiveCheckpointStore,
              let path = activeProviderPath(for: group, cid: cid),
              let activeProvider = (try? generationProvider(for: group)) ?? liveProvider(forPath: path) else {
            return false
        }
        let groupId = group.groupId()
        guard let snapshotData = checkpointStore.exportGroupSnapshotData(provider: activeProvider, groupId: groupId) else {
            return false
        }
        let fence = checkpointStore.currentOutboundFence(cid: cid, groupId: groupId)
        let epoch = group.epoch()
        let saved = store.saveVerifiedSnapshot(
            cid: cid,
            groupId: groupId,
            providerPath: path,
            epoch: epoch,
            outboundFence: fence,
            snapshotBytes: snapshotData,
            cursor: cursor,
            trigger: trigger
        )
        if saved {
            log.info(
                "mls_telemetry event=lkg_backup_saved trigger=\(trigger) cid=\(cid) epoch=\(epoch) bytes=\(snapshotData.count) outbound_fence=\(fence)",
                subsystems: .mls
            )
        }
        return saved
    }

    @discardableResult
    func recoverScopeFromLkgBackup(
        cid: String,
        expectedGroupId: Data? = nil,
        reason: String
    ) -> MlsLkgRestoreResult {
        guard let store = lkgBackupStore,
              let checkpointStore = receiveCheckpointStore,
              let owner = lkgOwnerFence else {
            return MlsLkgRestoreResult(restored: false, decision: .noBackup, cursor: nil, epoch: nil, trigger: nil)
        }
        let resolvedGroupId = expectedGroupId ?? (try? loadGroup(with: cid).groupId())
        let fence = checkpointStore.currentOutboundFence(cid: cid, groupId: resolvedGroupId)
        let result = store.restoreIfSafe(
            cid: cid,
            owner: owner,
            currentOutboundFence: fence,
            expectedGroupId: resolvedGroupId
        ) { [weak self] providerPath, groupId, snapshotBytes in
            guard let targetProvider = self?.liveProvider(forPath: providerPath) else {
                return false
            }
            return checkpointStore.restoreGroupSnapshotData(
                provider: targetProvider,
                groupId: groupId,
                payload: snapshotBytes
            )
        }
        if result.restored {
            invalidateGroupEpoch(cid: cid)
            log.warning(
                "mls_telemetry event=lkg_rollback_restored reason=\(reason) trigger=\(result.trigger ?? "unknown") cid=\(cid) epoch=\(result.epoch ?? 0)",
                subsystems: .mls
            )
        } else {
            log.warning(
                "mls_telemetry event=lkg_rollback_skipped reason=\(reason) decision=\(result.decision.rawValue) cid=\(cid)",
                subsystems: .mls
            )
        }
        return result
    }

    func createGroup(cid: String, generation: UInt64, groupId: Data) throws -> Group {
        assertMutationExecutor()
        receiveCheckpointStore?.invalidateForOutbound(cid: cid, groupId: groupId)
        guard generation > 0, !groupId.isEmpty, groupId.count <= 255 else {
            throw ClientError.Unexpected("Invalid generation-aware MLS GroupId.")
        }
        guard let provider else { throw ClientError.MlsNoProviderError() }
        guard let identity else { throw ClientError.MlsNoIdentityError() }
        let group = try Group.createWithGroupId(provider: provider, founder: identity, groupId: groupId)
        providerStateLock.lock()
        archiveScopesByGroupId[group.groupId()] = (cid, generation)
        providerStateLock.unlock()
        return group
    }

    func prepareRebootstrapCandidate(
        operationId: String,
        groupId: Data,
        keyPackages: [Data]
    ) throws -> MlsRebootstrapCandidate {
        assertMutationExecutor()
        guard UUID(uuidString: operationId) != nil,
              !groupId.isEmpty,
              groupId.count <= 255 else {
            throw ClientError.Unexpected("Invalid MLS rebootstrap candidate identity.")
        }
        guard let identity else { throw ClientError.MlsNoIdentityError() }
        guard let storageRoot = storageFolderURL ?? Self.defaultStorageFolderURL() else {
            throw CocoaError(.fileNoSuchFile)
        }
        if let scopeConfig = storageScopeConfig {
            try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
            try MlsStorageScope.validateOrStampDirectory(
                storageRoot,
                config: scopeConfig,
                adoptedFromLegacy: false
            )
        }
        let directory = storageRoot
            .appendingPathComponent("mls", isDirectory: true)
            .appendingPathComponent("rebootstrap", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let databaseURL = directory.appendingPathComponent(operationId + ".db")
        guard !FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw ClientError.Unexpected("MLS rebootstrap candidate already exists.")
        }
        let candidateProvider = try Provider.newWithPath(dbPath: databaseURL.path)
        let identityBytes = try identity.toBytes()
        let candidateIdentity = try Identity.fromBytes(
            provider: candidateProvider,
            data: identityBytes
        )
        guard let userId else { throw ClientError.MlsNoIdentityError() }
        try candidateProvider.storeIdentity(userId: userId, identityBytes: identityBytes)
        let group = try Group.createWithGroupId(
            provider: candidateProvider,
            founder: candidateIdentity,
            groupId: groupId
        )
        var welcome: Data?
        if !keyPackages.isEmpty {
            let packages = try keyPackages.map { try KeyPackage.fromBytes(data: $0) }
            let bundle = try group.addMembers(
                provider: candidateProvider,
                sender: candidateIdentity,
                newMembers: packages
            )
            welcome = bundle.welcome
            guard welcome != nil else {
                throw ClientError.Unexpected("MLS bootstrap Add did not produce Welcome bytes.")
            }
            try group.mergePendingCommit(provider: candidateProvider)
        }
        try group.saveState(provider: candidateProvider)
        let groupInfo = try group.exportGroupInfo(
            provider: candidateProvider,
            sender: candidateIdentity,
            withRatchetTree: true
        )
        return MlsRebootstrapCandidate(
            providerPath: databaseURL.path,
            groupId: groupId,
            epoch: group.epoch(),
            groupInfo: groupInfo,
            ratchetTree: group.exportRatchetTree().toBytes(),
            welcome: welcome
        )
    }

    func removeRebootstrapCandidate(at providerPath: String) throws {
        let candidateURL = URL(fileURLWithPath: providerPath).standardizedFileURL
        guard candidateURL.lastPathComponent.hasSuffix(".db"),
              candidateURL.deletingLastPathComponent().lastPathComponent == "rebootstrap" else {
            throw ClientError.Unexpected("Refusing to remove an untrusted candidate path.")
        }
        providerStateLock.lock()
        generationProviders.removeValue(forKey: providerPath)
        generationIdentities.removeValue(forKey: providerPath)
        providerContextByGroupId = providerContextByGroupId.filter { $0.value != providerPath }
        providerStateLock.unlock()
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: candidateURL.path + suffix)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    func activateRebootstrapCandidate(
        cid: String,
        generation: UInt64,
        operationId: String,
        candidate: MlsRebootstrapCandidate
    ) throws {
        if let installed = loadGenerationMarker(cid: cid), installed.generation >= generation {
            guard installed.generation == generation, installed.status == "active",
                  installed.operationId == operationId, installed.groupId == candidate.groupId,
                  installed.providerPath == candidate.providerPath else {
                throw ClientError.Unexpected("MLS activation owner or generation changed.")
            }
            let context = try generationContext(for: installed)
            let group = try Group.loadFromStorageWithGroupId(provider: context.provider, groupId: candidate.groupId)
            guard group.isOperational(), group.epoch() >= candidate.epoch else {
                throw ClientError.Unexpected("Installed MLS activation is not usable.")
            }
            // A receipt can be observed again after sync advanced this group. Do not replace
            // its marker/checkpoint with the candidate's old epoch or rewrite native state.
            return
        }
        let marker = GroupGenerationMarker(
            cid: cid,
            generation: generation,
            groupId: candidate.groupId,
            epoch: candidate.epoch,
            status: "active",
            operationId: operationId,
            providerPath: candidate.providerPath
        )
        let context = try generationContext(for: marker)
        let group = try Group.loadFromStorageWithGroupId(
            provider: context.provider,
            groupId: candidate.groupId
        )
        guard group.epoch() == candidate.epoch, group.isOperational() else {
            throw ClientError.Unexpected("Activated MLS rebootstrap candidate is not usable.")
        }
        providerStateLock.lock()
        providerContextByGroupId[candidate.groupId] = candidate.providerPath
        providerStateLock.unlock()
        try saveGenerationMarker(marker)
    }

    func loadGroup(with cid: String) throws -> Group {
        let pending = loadPendingGenerationJoin(cid: cid)
        // DEC084 candidates are private staging state until canonical receipt activation.
        let marker = pending?.candidateFenceVersion == 1 ? loadGenerationMarker(cid: cid) : (pending ?? loadGenerationMarker(cid: cid))
        if marker?.status == "checkpoint_corrupt" { throw ClientError("MLS recovery checkpoint is corrupt") }
        if marker?.status == "retired" { throw MlsError.GroupNotFound(message: "MLS membership was retired") }
        let context = try generationContext(for: marker)
        let group: Group
        if let marker, marker.generation > 0, let groupId = marker.groupId {
            group = try Group.loadFromStorageWithGroupId(provider: context.provider, groupId: groupId)
        } else {
            group = try Group.loadFromStorage(provider: context.provider, cid: cid)
        }
        let groupId = group.groupId()
        providerStateLock.lock()
        if let providerPath = marker?.providerPath {
            providerContextByGroupId[groupId] = providerPath
        } else {
            providerContextByGroupId.removeValue(forKey: groupId)
        }
        archiveScopesByGroupId[groupId] = (cid, marker?.generation ?? 0)
        groupEpochCache[cid] = group.epoch()
        providerStateLock.unlock()
        return group
    }

    func loadGroup(cid: String, generation: UInt64, groupId: Data) throws -> Group {
        guard let marker = loadGenerationMarker(cid: cid),
              marker.generation == generation,
              marker.groupId == groupId else {
            throw ClientError.Unexpected("MLS generation marker does not match authoritative GroupId.")
        }
        let context = try generationContext(for: marker)
        let group = try Group.loadFromStorageWithGroupId(provider: context.provider, groupId: groupId)
        if let providerPath = marker.providerPath {
            providerStateLock.lock()
            providerContextByGroupId[groupId] = providerPath
            providerStateLock.unlock()
        }
        return group
    }

    private func recoveryCheckpointURL(key: String) throws -> URL {
        guard let userId, let database = providerDatabaseURL else { throw ClientError.MlsNoProviderError() }
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return database.deletingLastPathComponent().appendingPathComponent("recovery-checkpoints", isDirectory: true)
            .appendingPathComponent(Self.storageNamespace(for: userId), isDirectory: true).appendingPathComponent(name + ".json")
    }

    func readRecoveryCheckpoint(key: String) throws -> Data? {
        recoveryCheckpointLock.lock(); defer { recoveryCheckpointLock.unlock() }
        let url = try recoveryCheckpointURL(key: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    func writeRecoveryCheckpoint(_ data: Data, key: String) throws {
        recoveryCheckpointLock.lock(); defer { recoveryCheckpointLock.unlock() }
        let url = try recoveryCheckpointURL(key: key)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        try handle.synchronize()
        guard try Data(contentsOf: url) == data else { throw ClientError("Recovery checkpoint readback failed") }
    }

    func removeRecoveryCheckpoint(key: String) throws {
        recoveryCheckpointLock.lock(); defer { recoveryCheckpointLock.unlock() }
        let url = try recoveryCheckpointURL(key: key)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func corruptGenerationCheckpoint(cid: String) -> GroupGenerationMarker {
        var marker = GroupGenerationMarker(cid: cid, generation: 0, groupId: nil, epoch: 0,
            status: "checkpoint_corrupt", operationId: nil)
        marker.candidateFenceVersion = 1
        return marker // Retain corrupt bytes and fail closed; never infer absence/new intent.
    }

    private func readGenerationCheckpoint(cid: String, key: String) -> GroupGenerationMarker? {
        do {
            let data = try readRecoveryCheckpoint(key: key) ?? userDefaults.data(forKey: key)
            guard let data else { return nil }
            return try JSONDecoder().decode(GroupGenerationMarker.self, from: data)
        } catch { return corruptGenerationCheckpoint(cid: cid) }
    }

    func loadGenerationMarker(cid: String) -> GroupGenerationMarker? {
        guard let key = generationMarkerKey(prefix: generationMarkerPrefix, cid: cid) else { return nil }
        return readGenerationCheckpoint(cid: cid, key: key)
    }

    func loadGenerationMarker(cid: String, generation: UInt64) -> GroupGenerationMarker? {
        guard let key = historicalGenerationMarkerKey(cid: cid, generation: generation) else { return nil }
        if let marker = readGenerationCheckpoint(cid: cid, key: key) { return marker }
        let current = loadGenerationMarker(cid: cid)
        return current?.generation == generation ? current : nil
    }

    func saveGenerationMarker(_ marker: GroupGenerationMarker) throws {
        recoveryCheckpointLock.lock(); defer { recoveryCheckpointLock.unlock() }
        guard let key = generationMarkerKey(prefix: generationMarkerPrefix, cid: marker.cid),
              let historicalKey = historicalGenerationMarkerKey(cid: marker.cid, generation: marker.generation) else {
            throw ClientError.MlsNoIdentityError()
        }
        let encoded = try JSONEncoder().encode(marker)
        try writeRecoveryCheckpoint(encoded, key: historicalKey)
        try writeRecoveryCheckpoint(encoded, key: key)
        userDefaults.set(encoded, forKey: key); userDefaults.set(encoded, forKey: historicalKey)
        if let groupId = marker.groupId {
            providerStateLock.lock()
            archiveScopesByGroupId[groupId] = (marker.cid, marker.generation)
            groupEpochCache.removeValue(forKey: marker.cid)
            providerStateLock.unlock()
        } else {
            invalidateGroupEpoch(cid: marker.cid)
        }
    }

    private func saveActiveGenerationMarker(_ marker: GroupGenerationMarker) throws {
        recoveryCheckpointLock.lock(); defer { recoveryCheckpointLock.unlock() }
        guard let key = generationMarkerKey(prefix: generationMarkerPrefix, cid: marker.cid) else {
            throw ClientError.MlsNoIdentityError()
        }
        let encoded = try JSONEncoder().encode(marker)
        try writeRecoveryCheckpoint(encoded, key: key)
        userDefaults.set(encoded, forKey: key)
        invalidateGroupEpoch(cid: marker.cid)
    }

    private func retiredLegacyMarker(_ marker: GroupGenerationMarker, epoch: UInt64? = nil) -> GroupGenerationMarker {
        .init(cid: marker.cid, generation: 0, groupId: marker.groupId, epoch: max(marker.epoch, epoch ?? 0),
              status: "retired", operationId: nil, providerPath: marker.providerPath)
    }

    func loadPendingGenerationJoin(cid: String) -> GroupGenerationMarker? {
        guard let key = generationMarkerKey(prefix: pendingGenerationJoinPrefix, cid: cid) else { return nil }
        return readGenerationCheckpoint(cid: cid, key: key)
    }

    func savePendingGenerationJoin(_ marker: GroupGenerationMarker) throws {
        recoveryCheckpointLock.lock(); defer { recoveryCheckpointLock.unlock() }
        guard let key = generationMarkerKey(prefix: pendingGenerationJoinPrefix, cid: marker.cid) else {
            throw ClientError.MlsNoIdentityError()
        }
        let encoded = try JSONEncoder().encode(marker)
        try writeRecoveryCheckpoint(encoded, key: key)
        userDefaults.set(encoded, forKey: key)
    }

    @discardableResult func removePendingGenerationJoin(cid: String, expected: GroupGenerationMarker? = nil) -> Bool {
        recoveryCheckpointLock.lock(); defer { recoveryCheckpointLock.unlock() }
        if let expected, loadPendingGenerationJoin(cid: cid) != expected { return false }
        guard let key = generationMarkerKey(prefix: pendingGenerationJoinPrefix, cid: cid) else { return false }
        do {
            let url = try recoveryCheckpointURL(key: key)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } catch { return false }
        providerStateLock.lock()
        externalJoinCandidateContexts.removeValue(forKey: cid)
        providerStateLock.unlock()
        userDefaults.removeObject(forKey: key)
        return true
    }

    private func generationMarkerKey(prefix: String, cid: String) -> String? {
        guard let userId else { return nil }
        return prefix + Self.storageNamespace(for: userId) + ":" + cid
    }

    private func historicalGenerationMarkerKey(cid: String, generation: UInt64) -> String? {
        guard let userId else { return nil }
        return historicalGenerationMarkerPrefix
            + Self.storageNamespace(for: userId)
            + ":"
            + cid
            + ":"
            + String(generation)
    }

    /// Presentation-only read of an already open provider, without candidate activation or hydration.
    func localGroupEpoch(cid: String) -> UInt64? {
        providerStateLock.lock()
        if let cached = groupEpochCache[cid] {
            providerStateLock.unlock()
            return cached
        }
        providerStateLock.unlock()

        let marker = loadGenerationMarker(cid: cid)
        if let marker, marker.status != "active" { return nil }
        let installedProvider: Provider?
        if let path = marker?.providerPath {
            providerStateLock.lock()
            installedProvider = generationProviders[path]
            providerStateLock.unlock()
        } else {
            installedProvider = provider
        }
        guard let installedProvider else { return nil }
        let group: Group?
        if let marker, marker.generation > 0, let groupId = marker.groupId {
            group = try? Group.loadFromStorageWithGroupId(provider: installedProvider, groupId: groupId)
        } else {
            group = try? Group.loadFromStorage(provider: installedProvider, cid: cid)
        }
        if let epoch = group?.epoch() {
            recordGroupEpoch(cid: cid, epoch: epoch)
            return epoch
        }
        return nil
    }

    func isGroupLoaded(cid: String) -> Bool {
        (try? loadGroup(with: cid)) != nil
    }

    /// A retained group can still load after a commit evicts this device. It cannot
    /// encrypt or decrypt current application messages, even when its epoch is current.
    /// A local pending commit is transient and must finish through its normal receipt.
    func hasNonOperationalGroup(cid: String) -> Bool {
        guard let group = try? loadGroup(with: cid) else { return false }
        return !group.isOperational() && !group.hasPendingCommit()
    }

    func loadOrCreateGroup(with cid: String) throws -> Group {
        do {
            let group = try loadGroup(with: cid)
            return group
        } catch let error {
            guard let error = error as? MlsError else {
                throw error
            }
            switch error {
            case .GroupNotFound(let message):
                let group = try createGroup(with: cid)
                return group
            default:
                throw error
            }
        }
    }
    
    func getStoredGroupIdList() throws -> [String] {
        guard let provider else {
            throw ClientError.MlsNoProviderError()
        }
        
        return try provider.storedGroupIds()
    }
    
    

    func addMember(to group: Group, memberKeyPackages: [KeyPackage]) throws -> CommitBundle {
        assertMutationExecutor()
        receiveCheckpointStore?.invalidateForOutbound(groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)
        
        if group.hasPendingCommit() {
            throw ClientError.Unexpected("MLS mutation pending; reconcile server ACK before retry")
        }
        log.debug("TTTTT AAAA BEFORE ADD MEMBER, EPOCH: \(group.epoch())")
        let commitBunddle = try group.addMembers(provider: provider, sender: identity, newMembers: memberKeyPackages)
        try group.saveState(provider: provider)
        log.debug("TTTTT AAAA AFTER ADD MEMBER, EPOCH: \(group.epoch())")
        return commitBunddle
    }

    /// Stages a solo self-update commit (used when creating an E2EE channel with 0 recipient KeyPackages
    /// so the creator commits epoch `0 -> 1` with valid `ratchet_tree` + `group_info` for deferred External Join).
    func selfUpdate(in group: Group) throws -> CommitBundle {
        assertMutationExecutor()
        receiveCheckpointStore?.invalidateForOutbound(groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)

        if group.hasPendingCommit() {
            throw ClientError.Unexpected("MLS mutation pending; reconcile server ACK before retry")
        }
        let commitBundle = try group.selfUpdate(provider: provider, sender: identity)
        try group.saveState(provider: provider)
        return commitBundle
    }

    func removeMember(_ userId: String, in group: Group) throws -> CommitBundle {
        assertMutationExecutor()
        receiveCheckpointStore?.invalidateForOutbound(groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)
        let commitBundle = try group.removeUser(provider: provider, sender: identity, userId: userId)
        return commitBundle
    }

    func removeMembers(_ userIds: [String], in group: Group) throws -> CommitBundle {
        assertMutationExecutor()
        receiveCheckpointStore?.invalidateForOutbound(groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)
        traceRemovalLeaves(userIds, group: group)
        log.debug("TTTTT AAAA BEFORE REMOVE USER, EPOCH: \(group.epoch())")
        let usersWithLeaves = userIds.filter { !group.membersByUserId(userId: $0).isEmpty }
        let commitBundle: CommitBundle
        if usersWithLeaves.isEmpty {
            // Active target had no local leaf (e.g., accepted deferred invite before External Join);
            // advance epoch with self-update so Bellboy records mls_excluded cleanly.
            commitBundle = try group.commitSelfUpdateWithRemovals(
                provider: provider,
                sender: identity,
                removeUserIds: []
            )
        } else {
            commitBundle = try group.removeUsers(provider: provider, sender: identity, userIds: usersWithLeaves)
        }
        try group.saveState(provider: provider)
        log.debug("TTTTT AAAA AFTER REMOVE USER, EPOCH: \(group.epoch())")
        return commitBundle
    }

    func keyPackageWorkStore(origin: String) throws -> MlsKeyPackageWorkStore {
        assertMutationExecutor()
        guard let userId, let currentDeviceId, let identity, let provider, let providerDatabaseURL,
              try provider.loadIdentity() == identity.toBytes() else { throw ClientError.MlsNoIdentityError() }
        let signer = identity.signaturePublicKey().base64EncodedString()
        return MlsKeyPackageWorkStore(root: providerDatabaseURL.appendingPathExtension("key-package-work"), scope: [origin, userId, currentDeviceId, signer].joined(separator: "|"))
    }
    func probeKeyPackageOwnership(_ refs: [Data]) throws -> [Bool] {
        assertMutationExecutor()
        guard let identity, let provider, try provider.loadIdentity() == identity.toBytes() else { throw ClientError.MlsNoIdentityError() }
        return try refs.map { ref in
            guard ref.count == 32 else { throw ClientError.Unexpected("key_package_reference_invalid") }
            return try identity.ownsKeyPackageRef(provider: provider, reference: ref)
        }
    }
    func generateKeyPackageBatch(
        count: Int,
        lifetimeSecs: UInt64? = MlsClient.defaultKeyPackageLifetimeSeconds
    ) throws -> [(Data, Data)] {
        assertMutationExecutor()
        guard (1...100).contains(count), let identity, let provider else { throw ClientError.MlsNoIdentityError() }
        return try identity.keyPackagesWithLifetime(
            provider: provider,
            count: UInt32(count),
            lifetimeSecs: lifetimeSecs
        ).map { (try $0.toBytes(), try $0.hashRef(provider: provider)) }
    }

    func keyPackageUploadProviderId() throws -> String {
        assertMutationExecutor()
        guard let identity, let provider, try provider.loadIdentity() == identity.toBytes() else { throw ClientError.MlsNoIdentityError() }
        return try provider.keyPackageUploadProviderId()
    }

    func prepareKeyPackageUpload(
        id: String,
        scope: String,
        nativeProviderId: String,
        count: Int,
        lifetimeSecs: UInt64? = MlsClient.defaultKeyPackageLifetimeSeconds
    ) throws -> [(Data, Data)] {
        assertMutationExecutor()
        guard (1...100).contains(count), let identity, let provider, try provider.loadIdentity() == identity.toBytes() else { throw ClientError.MlsNoIdentityError() }
        let scopeHash = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        let bytes = try identity.prepareKeyPackageUploadWithLifetime(
            provider: provider,
            operationId: id,
            scope: scopeHash,
            expectedProviderId: nativeProviderId,
            count: UInt32(count),
            lifetimeSecs: lifetimeSecs
        )
        guard bytes.count == count, bytes.allSatisfy({ validateKeyPackageBytes(data: $0) }) else { throw MlsKeyPackageBatchInvalid() }
        return try bytes.map { ($0, try KeyPackage.fromBytes(data: $0).hashRef(provider: provider)) }
    }

    func recoverKeyPackageUpload(id: String, scope: String) throws -> [(Data, Data)]? {
        assertMutationExecutor()
        guard let identity, let provider, try provider.loadIdentity() == identity.toBytes() else { throw ClientError.MlsNoIdentityError() }
        let scopeHash = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        guard let bytes = try identity.recoverKeyPackageUpload(provider: provider, operationId: id, scope: scopeHash) else { return nil }
        guard (1...100).contains(bytes.count), bytes.allSatisfy({ validateKeyPackageBytes(data: $0) }) else { throw MlsKeyPackageBatchInvalid() }
        return try bytes.map { ($0, try KeyPackage.fromBytes(data: $0).hashRef(provider: provider)) }
    }

    /// Creates a KeyPackage using OpenMLS Wave 0's configurable lifetime API (default 30 days = `2_592_000s`).
    func createKeyPackageWithLifetime(
        lifetimeSecs: UInt64? = MlsClient.defaultKeyPackageLifetimeSeconds
    ) throws -> KeyPackage {
        assertMutationExecutor()
        guard let provider else { throw ClientError.MlsNoProviderError() }
        guard let identity else { throw ClientError.MlsNoIdentityError() }
        return try identity.keyPackageWithLifetime(provider: provider, lifetimeSecs: lifetimeSecs)
    }

    func getKeyPackage(
        lifetimeSecs: UInt64? = MlsClient.defaultKeyPackageLifetimeSeconds
    ) -> Data? {
        assertMutationExecutor()
        guard let provider else {
            return nil
        }
        guard let identity else {
            return nil
        }
        guard let keyPackage = try? identity.keyPackageWithLifetime(
            provider: provider,
            lifetimeSecs: lifetimeSecs
        ) else { return nil }
        return try? keyPackage.toBytes()
    }

    func getKeyPackage(
        count: Int,
        lifetimeSecs: UInt64? = MlsClient.defaultKeyPackageLifetimeSeconds
    ) throws -> [Data] {
        assertMutationExecutor()
        guard (1...100).contains(count) else {
            throw ClientError.Unexpected("MLS KeyPackage count must be between 1 and 100.")
        }
        guard let provider else { throw ClientError.MlsNoProviderError() }
        guard let identity else { throw ClientError.MlsNoIdentityError() }
        let keyPackages = try identity.keyPackagesWithLifetime(
            provider: provider,
            count: UInt32(count),
            lifetimeSecs: lifetimeSecs
        )
        return try keyPackages.map { try $0.toBytes() }
    }

    func encrypt(
        inputData: Data,
        in group: Group,
        trace: E2eeSendTrace.Context? = nil
    ) throws -> Data {
        assertMutationExecutor()
        let provider: Provider
        let identity: Identity
        do {
            (provider, identity) = try generationContext(for: group)
        } catch {
            trace?.failure(stage: "mls_precondition_failed", error: error)
            throw error
        }

        let epoch = UInt64(group.epoch())
        log.info(
            "mls_group_health stage=before_create epoch=\(epoch) operational=\(group.isOperational()) "
                + "pending_commit=\(group.hasPendingCommit()) member_count=\(group.members().count) "
                + "self_member_count=\(userId.map { group.membersByUserId(userId: $0).count } ?? -1)",
            subsystems: .mls
        )
        let createStartedAt = E2eeSendTrace.nowNanoseconds()
        trace?.info(
            stage: "mls_create_started",
            epoch: epoch,
            payloadBytes: inputData.count,
            authenticatedAAD: false
        )
        let encryptedData: Data
        do {
            receiveCheckpointStore?.invalidateForOutbound(groupId: group.groupId())
            captureArchive(group)
            encryptedData = try group.createMessage(
                provider: provider,
                sender: identity,
                plaintext: inputData
            )
        } catch {
            trace?.failure(
                stage: "mls_create_failed",
                error: error,
                epoch: epoch,
                operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: createStartedAt)
            )
            throw error
        }
        trace?.info(
            stage: "mls_create_succeeded",
            epoch: epoch,
            ciphertextBytes: encryptedData.count,
            operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: createStartedAt),
            authenticatedAAD: false
        )

        let saveStartedAt = E2eeSendTrace.nowNanoseconds()
        trace?.info(stage: "mls_state_save_started", epoch: epoch)
        do {
            try group.saveState(provider: provider)
        captureArchive(group)
        } catch {
            trace?.failure(
                stage: "mls_state_save_failed",
                error: error,
                epoch: epoch,
                operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: saveStartedAt)
            )
            throw error
        }
        trace?.info(
            stage: "mls_state_save_succeeded",
            epoch: epoch,
            operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: saveStartedAt)
        )
        return encryptedData
    }

    func encrypt(
        inputData: Data,
        aad: Data,
        in group: Group,
        trace: E2eeSendTrace.Context? = nil
    ) throws -> Data {
        assertMutationExecutor()
        let provider: Provider
        let identity: Identity
        do {
            (provider, identity) = try generationContext(for: group)
        } catch {
            trace?.failure(stage: "mls_precondition_failed", error: error)
            throw error
        }

        let epoch = UInt64(group.epoch())
        let createStartedAt = E2eeSendTrace.nowNanoseconds()
        trace?.info(
            stage: "mls_create_started",
            epoch: epoch,
            payloadBytes: inputData.count,
            authenticatedAAD: true
        )
        let encryptedData: Data
        do {
            receiveCheckpointStore?.invalidateForOutbound(groupId: group.groupId())
            captureArchive(group)
            encryptedData = try group.createMessageWithAad(
                provider: provider,
                sender: identity,
                plaintext: inputData,
                aad: aad
            )
        } catch {
            trace?.failure(
                stage: "mls_create_failed",
                error: error,
                epoch: epoch,
                operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: createStartedAt)
            )
            throw error
        }
        trace?.info(
            stage: "mls_create_succeeded",
            epoch: epoch,
            ciphertextBytes: encryptedData.count,
            operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: createStartedAt),
            authenticatedAAD: true
        )

        let saveStartedAt = E2eeSendTrace.nowNanoseconds()
        trace?.info(stage: "mls_state_save_started", epoch: epoch)
        do {
            try group.saveState(provider: provider)
        captureArchive(group)
        } catch {
            trace?.failure(
                stage: "mls_state_save_failed",
                error: error,
                epoch: epoch,
                operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: saveStartedAt)
            )
            throw error
        }
        trace?.info(
            stage: "mls_state_save_succeeded",
            epoch: epoch,
            operationMilliseconds: E2eeSendTrace.elapsedMilliseconds(since: saveStartedAt)
        )
        return encryptedData
    }

    func mergePendingCommit(in cid: ChannelId) throws {
        assertMutationExecutor()
        let group = try loadGroup(with: cid.rawValue)
        receiveCheckpointStore?.invalidateForOutbound(cid: cid.rawValue, groupId: group.groupId())
        let provider = try generationProvider(for: group)
        captureArchive(group)
        try group.mergePendingCommit(provider: provider)
        try group.saveState(provider: provider)
        captureArchive(group)
    }

    func clearPendingCommit(in cid: ChannelId) throws {
        assertMutationExecutor()
        let group = try loadGroup(with: cid.rawValue)
        let provider = try generationProvider(for: group)
        try group.clearPendingCommit(provider: provider)
        try group.saveState(provider: provider)
    }

    func commitPendingProposal(in cid: ChannelId) throws {
        assertMutationExecutor()
        let group = try loadGroup(with: cid.rawValue)
        receiveCheckpointStore?.invalidateForOutbound(cid: cid.rawValue, groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)
        try group.commitPendingProposals(provider: provider, sender: identity)
    }

    func clearPendingProposal(in cid: ChannelId) throws {
        assertMutationExecutor()
        let group = try loadGroup(with: cid.rawValue)
        let provider = try generationProvider(for: group)
        try group.clearPendingProposals(provider: provider)
    }

    func exportGroupInfo(of group: Group, withRatchetTree: Bool = true) throws -> Data {
        let (provider, identity) = try generationContext(for: group)
        return try group.exportGroupInfo(provider: provider, sender: identity, withRatchetTree: true)
    }

    func exportEpochArchive(of group: Group) throws -> ExportedEpochArchiveV2 {
        try group.archiveEpochV2()
    }

    func decryptArchivedApplication(
        cid: String,
        generation: UInt64,
        archive: Data,
        snapshot: Data,
        ciphertext: Data,
        allowOwnMessages: Bool = false,
        maxForwardDistance: UInt32 = 0
    ) throws -> MlsArchivedApplicationMessage {
        guard generation == 0 || loadGenerationMarker(cid: cid, generation: generation) != nil else {
            throw ClientError.Unexpected("Missing trusted MLS generation mapping for archive restore.")
        }
        let marker = generation == 0 ? nil : loadGenerationMarker(cid: cid, generation: generation)
        let provider = try generationProvider(for: marker)
        let archived = try decryptEpochArchiveV2(
            provider: provider,
            archive: archive,
            snapshot: snapshot,
            ciphertext: ciphertext,
            allowOwnMessages: allowOwnMessages,
            maxForwardDistance: maxForwardDistance
        )
        guard archived.content.count <= 16 * 1024 * 1024 else { throw E2eeArchiveError.invalidData }
        let payload = try JSONDecoder().decode(E2ePayload.self, from: archived.content)
        return MlsArchivedApplicationMessage(
            plaintext: archived.content,
            payload: payload,
            aad: archived.aad,
            epoch: archived.epoch,
            senderIndex: archived.senderIndex,
            senderGeneration: archived.generation,
            ownMessage: archived.ownMessage
        )
    }

    func encrypt(data: Data, in group: Group) throws -> Data {
        assertMutationExecutor()
        receiveCheckpointStore?.invalidateForOutbound(groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)
        captureArchive(group)
        let encryptedData = try group.createMessage(provider: provider, sender: identity, plaintext: data)
        try group.saveState(provider: provider)
        captureArchive(group)
        return encryptedData
    }

    /// Read retained history without advancing either the historical ratchet or
    /// current provider. A disposable loaded Group owns deferred in-memory secrets.
    func processRetainedHistoricalApplication(data: Data, cid: String, generation: UInt64) throws -> MlsProcessedApplicationMessage {
        assertMutationExecutor()
        guard let current = loadGenerationMarker(cid: cid), current.status == "active",
              generation < current.generation else { throw ClientError.Unexpected("Historical MLS scope is not retained.") }
        let historical = loadGenerationMarker(cid: cid, generation: generation)
        let context: Provider
        let group: Group
        if let historical {
            guard historical.cid == cid, historical.generation == generation, historical.status == "active",
                  let groupId = historical.groupId, groupId != current.groupId else {
                throw ClientError.Unexpected("Historical MLS checkpoint is uncertain.")
            }
            context = try generationProvider(for: historical)
            group = try Group.loadFromStorageWithGroupId(provider: context, groupId: groupId)
        } else {
            // Legacy generation zero predates generation markers. Its CID-bound
            // group remains in the original native database after new GroupId install.
            guard generation == 0, let provider else { throw ClientError.MlsNoProviderError() }
            context = provider
            group = try Group.loadFromStorage(provider: context, cid: cid)
            guard group.groupId() != current.groupId else { throw ClientError.Unexpected("Historical MLS group aliases current generation.") }
        }
        let processed = try group.processMessageDeferred(provider: context, msg: data)
        guard processed.messageType == .applicationMessage, let content = processed.content else {
            throw ClientError.Unexpected("Expected retained MLS application message.")
        }
        return MlsProcessedApplicationMessage(plaintext: content, payload: try JSONDecoder().decode(E2ePayload.self, from: content),
            aad: processed.aad, epoch: processed.epoch, senderIndex: processed.senderIndex, resultingGroupEpoch: group.epoch())
    }

    func processApplicationMessage(data: Data, in group: Group) throws -> MlsProcessedApplicationMessage {
        assertMutationExecutor()
        let provider = try generationProvider(for: group)
        captureArchive(group)
        let processedMessage = try group.processMessageDeferred(provider: provider, msg: data)
        guard processedMessage.messageType == .applicationMessage else {
            throw ClientError.Unexpected("Expected an MLS application message.")
        }
        guard let content = processedMessage.content else {
            throw ClientError.Unexpected("Decrypt messsage failed: content not found.")
        }
        let e2ePayload = try JSONDecoder().decode(E2ePayload.self, from: content)
        return MlsProcessedApplicationMessage(
            plaintext: content,
            payload: e2ePayload,
            aad: processedMessage.aad,
            epoch: processedMessage.epoch,
            senderIndex: processedMessage.senderIndex,
            resultingGroupEpoch: group.epoch()
        )
    }

    /// Lock-free (w.r.t. global `Provider` mutex) batch application decryption executed by
    /// `MlsParallelSyncScheduler` Stage A workers while holding the group's per-scope lease.
    func decryptApplicationBatchDeferred(
        ciphertexts: [Data],
        in group: Group
    ) throws -> MlsBatchDecryptResult {
        try MlsParallelSyncScheduler.decryptApplicationBatchDeferred(
            group: group,
            ciphertexts: ciphertexts
        )
    }

    func saveState(of group: Group) throws {
        assertMutationExecutor()
        let provider = try generationProvider(for: group)
        try group.saveState(provider: provider)
        providerStateLock.lock()
        if let cid = archiveScopesByGroupId[group.groupId()]?.0 {
            groupEpochCache[cid] = group.epoch()
        }
        providerStateLock.unlock()
        captureArchive(group)
    }

    /// Persists multiple mutated MLS groups in ONE SQLite WAL `SAVEPOINT` per owning `Provider`
    /// via `Provider.saveGroupStatesBatch(groups:)`. Must execute on `MlsMutationExecutor` (Stage B).
    func saveStatesBatch(of groups: [Group]) throws {
        assertMutationExecutor()
        guard !groups.isEmpty else { return }
        if groups.count == 1, let only = groups.first {
            try saveState(of: only)
            return
        }
        var buckets: [(provider: Provider, groups: [Group])] = []
        for group in groups {
            let owningProvider = try generationProvider(for: group)
            if let idx = buckets.firstIndex(where: { $0.provider === owningProvider }) {
                buckets[idx].groups.append(group)
            } else {
                buckets.append((owningProvider, [group]))
            }
        }
        for bucket in buckets {
            try bucket.provider.saveGroupStatesBatch(groups: bucket.groups)
            providerStateLock.lock()
            for group in bucket.groups {
                if let cid = archiveScopesByGroupId[group.groupId()]?.0 {
                    groupEpochCache[cid] = group.epoch()
                }
            }
            providerStateLock.unlock()
            for group in bucket.groups {
                captureArchive(group)
            }
        }
    }

    /// Processes an MLS protocol message and preserves its type plus before/after epoch metadata.
    /// Commit callers write the durable event proof before this call, validate the returned epoch,
    /// and then explicitly store the complete group with `saveState(of:)`.
    func processProtocolMessage(data: Data, in group: Group) throws -> MlsProcessedProtocolMessage {
        assertMutationExecutor()
        let provider = try generationProvider(for: group)
        let epochBefore = group.epoch()
        captureArchive(group, role: "backup")
        let processedMessage = try group.processMessage(provider: provider, msg: data)
        return try protocolMessageResult(
            processedMessage,
            group: group,
            epochBefore: epochBefore
        )
    }

    /// Processes a durable protocol event at the Delivery Service timestamp bound to its
    /// persisted envelope. Historical callers must not substitute the receiver wall clock.
    func processProtocolMessage(
        data: Data,
        in group: Group,
        serverAcceptedAt: Date
    ) throws -> MlsProcessedProtocolMessage {
        assertMutationExecutor()
        let provider = try generationProvider(for: group)
        let acceptedAtSeconds = serverAcceptedAt.timeIntervalSince1970.rounded(.down)
        guard acceptedAtSeconds.isFinite,
              acceptedAtSeconds >= 0,
              acceptedAtSeconds <= Double(UInt64.max) else {
            throw ClientError.Unexpected("Invalid historical MLS acceptance timestamp.")
        }
        let epochBefore = group.epoch()
        captureArchive(group, role: "backup")
        let processedMessage = try group.processMessageAt(
            provider: provider,
            msg: data,
            serverAcceptedAtSeconds: UInt64(acceptedAtSeconds)
        )
        return try protocolMessageResult(
            processedMessage,
            group: group,
            epochBefore: epochBefore
        )
    }

    private func protocolMessageResult(
        _ processedMessage: ProcessedMessage,
        group: Group,
        epochBefore: UInt64
    ) throws -> MlsProcessedProtocolMessage {
        let metadata = MlsProcessedProtocolMetadata(
            messageEpoch: processedMessage.epoch,
            senderIndex: processedMessage.senderIndex,
            aad: processedMessage.aad,
            groupEpochBefore: epochBefore,
            groupEpochAfter: group.epoch()
        )
        switch processedMessage.messageType {
        case .proposal:
            return .proposal(metadata)
        case .commit:
            return .commit(metadata)
        case .applicationMessage:
            throw ClientError.Unexpected("Expected an MLS protocol message.")
        }
    }

    private func legacyWelcomeActivationKey(cid: String) throws -> String {
        guard let key = generationMarkerKey(prefix: "ermis_mls_legacy_welcome_activation_v1:", cid: cid) else {
            throw ClientError.MlsNoIdentityError()
        }
        return key
    }

    private func legacyWelcomeActivation(cid: String) throws -> LegacyWelcomeActivation? {
        let key = try legacyWelcomeActivationKey(cid: cid)
        guard let data = try readRecoveryCheckpoint(key: key) else { return nil }
        return try JSONDecoder().decode(LegacyWelcomeActivation.self, from: data)
    }

    func hasRetiredLegacyBinding(cid: String) -> Bool {
        guard let marker = loadGenerationMarker(cid: cid) else { return false }
        return marker.generation == 0 && marker.status == "retired"
    }

    func hasPreparedLegacyWelcome(cid: String) throws -> Bool {
        guard hasRetiredLegacyBinding(cid: cid) else { return false }
        return try legacyWelcomeActivation(cid: cid) != nil
    }

    private func primaryLegacyGroup(cid: String, provider: Provider) throws -> Group? {
        do { return try Group.loadFromStorage(provider: provider, cid: cid) }
        catch let error as MlsError {
            if case .GroupNotFound = error { return nil }
            throw error
        }
    }

    private func prepareLegacyWelcome(
        marker: GroupGenerationMarker, welcome: Data, ratchetTree: RatchetTree,
        expectedEpoch: UInt64?, groupId: Data?, provider: Provider
    ) throws -> Group {
        let cid = marker.cid
        let expectedGroupId = Data(cid.utf8)
        let replacingNonOperational = marker.status == "active" && hasNonOperationalGroup(cid: cid)
        let advancesEpoch = expectedEpoch.map { replacingNonOperational ? $0 >= marker.epoch : $0 > marker.epoch } ?? false
        guard let expectedEpoch, advancesEpoch,
              groupId == nil || groupId == expectedGroupId,
              marker.groupId == nil || marker.groupId == expectedGroupId,
              let deviceId = currentDeviceId, loadPendingGenerationJoin(cid: cid) == nil else {
            throw ClientError.Unexpected("Legacy Welcome does not advance the retired device scope.")
        }
        let retired = retiredLegacyMarker(marker)
        let key = try legacyWelcomeActivationKey(cid: cid)
        let proof = LegacyWelcomeActivation(deviceId: deviceId, retired: retired, epoch: expectedEpoch,
                                            welcomeDigest: Data(SHA256.hash(data: welcome)))
        let primary = try primaryLegacyGroup(cid: cid, provider: provider)
        if let retained = try legacyWelcomeActivation(cid: cid) {
            guard retained == proof, marker == retired else {
                throw ClientError.Unexpected("Another legacy Welcome activation is pending.")
            }
            if let primary, primary.epoch() >= expectedEpoch {
                guard primary.epoch() == expectedEpoch, primary.isOperational() else {
                    throw ClientError.Unexpected("Legacy Welcome native readback does not match its checkpoint.")
                }
                return primary
            }
        } else {
            guard marker.status == "retired" || marker.status == "active" else {
                throw ClientError.Unexpected("Legacy Welcome has no retired membership binding.")
            }
            if marker.status == "active" {
                do {
                    let existing = try loadGroup(with: cid)
                    if existing.isOperational() || existing.hasPendingCommit() {
                        throw ClientError.Unexpected("Legacy Welcome cannot replace a readable active group.")
                    }
                    guard expectedEpoch >= existing.epoch() else {
                        throw ClientError.Unexpected("Legacy Welcome does not advance the evicted device scope.")
                    }
                } catch let error as MlsError {
                    guard case .GroupNotFound = error else { throw error }
                }
            }
            let primaryCompatible = primary.map {
                replacingNonOperational ? ($0.epoch() <= expectedEpoch && !$0.isOperational()) : ($0.epoch() < expectedEpoch)
            } ?? true
            guard primaryCompatible else {
                throw ClientError.Unexpected("Primary MLS state has no matching Welcome checkpoint.")
            }
            try saveActiveGenerationMarker(retired)
            try writeRecoveryCheckpoint(JSONEncoder().encode(proof), key: key)
        }
        let group: Group
        do {
            group = try Group.joinWithWelcomeWithPolicy(provider: provider, welcome: welcome, ratchetTree: ratchetTree,
                                                        allowExpiredTreeLeaves: allowExpiredJoinTreeLeaves)
        } catch {
            // Native Welcome persists the group and consumes its KeyPackage in one transaction.
            // A thrown native error leaves neither published, so a genuine missing key can fall back.
            try removeRecoveryCheckpoint(key: key)
            throw error
        }
        guard group.groupId() == expectedGroupId, group.epoch() == expectedEpoch, group.isOperational() else {
            throw ClientError.Unexpected("Installed legacy Welcome does not match its scope.")
        }
        return group
    }

    func finishLegacyWelcomeActivation(cid: String, welcome: Data, epoch: UInt64) throws {
        assertMutationExecutor()
        guard let proof = try legacyWelcomeActivation(cid: cid),
              proof.deviceId == currentDeviceId, proof.epoch == epoch,
              proof.welcomeDigest == Data(SHA256.hash(data: welcome)),
              loadGenerationMarker(cid: cid) == proof.retired,
              loadPendingGenerationJoin(cid: cid) == nil,
              let provider, let group = try primaryLegacyGroup(cid: cid, provider: provider),
              group.epoch() == epoch, group.isOperational() else {
            throw ClientError.Unexpected("Prepared legacy Welcome changed before activation.")
        }
        let active = GroupGenerationMarker(cid: cid, generation: 0, groupId: group.groupId(), epoch: epoch,
                                           status: "active", operationId: nil)
        try saveGenerationMarker(active)
        guard loadGenerationMarker(cid: cid) == active, try loadGroup(with: cid).epoch() == epoch else {
            throw ClientError.Unexpected("Legacy Welcome binding failed readback.")
        }
        captureArchive(group)
        try removeRecoveryCheckpoint(key: legacyWelcomeActivationKey(cid: cid))
    }

    @discardableResult
    func joinWithWelcome(
        cid: String,
        welcome: Data,
        ratchetTree: RatchetTree,
        generation: UInt64 = 0,
        groupId: Data? = nil,
        expectedEpoch: UInt64? = nil
    ) throws -> Group {
        assertMutationExecutor()
        guard let provider else {
            throw ClientError.MlsNoProviderError()
        }
        if generation == 0, let marker = loadGenerationMarker(cid: cid) {
            guard marker.generation == 0 else {
                throw ClientError.Unexpected("Legacy Welcome cannot replace a newer generation.")
            }
            return try prepareLegacyWelcome(marker: marker, welcome: welcome, ratchetTree: ratchetTree,
                                            expectedEpoch: expectedEpoch, groupId: groupId, provider: provider)
        }
        log.debug("[MLS] Join with welcome", subsystems: .mls)
        let group = try Group.joinWithWelcomeWithPolicy(provider: provider, welcome: welcome, ratchetTree: ratchetTree,
                                                       allowExpiredTreeLeaves: allowExpiredJoinTreeLeaves)
        if generation > 0 {
            guard let groupId, group.groupId() == groupId else {
                throw ClientError.Unexpected("Welcome GroupId does not match authoritative generation.")
            }
            try saveGenerationMarker(
                GroupGenerationMarker(
                    cid: cid,
                    generation: generation,
                    groupId: groupId,
                    epoch: group.epoch(),
                    status: "active",
                    operationId: nil
                )
            )
        }
        providerStateLock.lock()
        archiveScopesByGroupId[group.groupId()] = (cid, generation)
        providerStateLock.unlock()
        captureArchive(group)
        return group
    }

    func ownsDeviceId(_ deviceId: String, userId: UserId) -> Bool {
        deviceIdStore.owns(deviceId: deviceId, for: userId)
    }

    func externalJoin(groupInfo: Data, expectedGroupId: Data? = nil) throws -> ExternalJoinResult {
        assertMutationExecutor()
        if let expectedGroupId {
            receiveCheckpointStore?.invalidateForOutbound(groupId: expectedGroupId)
        }
        guard let provider else {
            throw ClientError.MlsNoProviderError()
        }
        guard let identity else {
            throw ClientError.MlsNoIdentityError()
        }
        let externalJoinResult = try joinExternalWithPolicy(provider: provider, identity: identity, groupInfo: groupInfo,
                                                           ratchetTree: nil, allowExpiredTreeLeaves: allowExpiredJoinTreeLeaves)
        receiveCheckpointStore?.invalidateForOutbound(groupId: externalJoinResult.group.groupId())
        if let expectedGroupId, externalJoinResult.group.groupId() != expectedGroupId {
            throw ClientError.Unexpected(
                "External-join GroupId does not match authoritative generation."
            )
        }
        return externalJoinResult
    }

    func externalJoinIsolated(cid: String, generation: UInt64, groupInfo: Data, expectedGroupId: Data?) throws -> ExternalJoinResult {
        try externalJoinIsolated(cid: cid, generation: generation, groupInfo: groupInfo, expectedGroupId: expectedGroupId,
                                 expectedTargetEpoch: nil)
    }

    func externalJoinIsolated(cid: String, generation: UInt64, groupInfo: Data, expectedGroupId: Data?,
                              expectedTargetEpoch: UInt64?) throws -> ExternalJoinResult {
        assertMutationExecutor()
        receiveCheckpointStore?.invalidateForOutbound(cid: cid, groupId: expectedGroupId)
        guard provider != nil, let identity, let userId, let providerDatabaseURL else {
            throw ClientError.MlsNoIdentityError()
        }
        guard loadPendingGenerationJoin(cid: cid) == nil else { throw ClientError("External join outcome pending") }
        guard try !hasPreparedLegacyWelcome(cid: cid) else {
            throw ClientError.Unexpected("A legacy Welcome is awaiting its local anchor.")
        }
        let baseMarker = try JSONEncoder().encode(loadGenerationMarker(cid: cid))
        let baseEpoch = activeGroupEpoch(cid: cid)
        let root = providerDatabaseURL.deletingLastPathComponent().appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent(UUID().uuidString + ".db").path
        var committed = false
        var candidate: Provider?
        var candidateIdentity: Identity?
        var joinResult: ExternalJoinResult?
        defer {
            if !committed {
                providerStateLock.lock()
                generationProviders.removeValue(forKey: path)
                generationIdentities.removeValue(forKey: path)
                if let candidate, externalJoinCandidateContexts[cid]?.provider === candidate {
                    providerStateLock.lock()
        externalJoinCandidateContexts.removeValue(forKey: cid)
        providerStateLock.unlock()
                }
                providerStateLock.unlock()
                joinResult = nil
                candidateIdentity = nil
                candidate = nil
                for suffix in ["", "-wal", "-shm"] {
                    let filePath = path + suffix
                    if FileManager.default.fileExists(atPath: filePath) {
                        try? FileManager.default.removeItem(atPath: filePath)
                    }
                }
            }
        }
        let createdCandidate = try Provider.newWithPath(dbPath: path)
        candidate = createdCandidate
        let identityBytes = try identity.toBytes()
        let createdIdentity = try Identity.fromBytes(provider: createdCandidate, data: identityBytes)
        candidateIdentity = createdIdentity
        try createdCandidate.storeIdentity(userId: userId, identityBytes: identityBytes)
        let result = try joinExternalWithPolicy(provider: createdCandidate, identity: createdIdentity, groupInfo: groupInfo,
                                                ratchetTree: nil, allowExpiredTreeLeaves: allowExpiredJoinTreeLeaves)
        joinResult = result
        if let expectedGroupId, result.group.groupId() != expectedGroupId {
            throw ClientError.Unexpected("External recovery group identity mismatch.")
        }
        if result.group.hasPendingCommit() { try result.group.mergePendingCommit(provider: createdCandidate) }
        if let expectedTargetEpoch, result.group.epoch() != expectedTargetEpoch {
            throw ClientError.Unexpected("External recovery GroupInfo epoch mismatch.")
        }
        try result.group.saveState(provider: createdCandidate)
        providerStateLock.lock()
        generationProviders[path] = createdCandidate
        generationIdentities[path] = createdIdentity
        externalJoinCandidateContexts[cid] = (result.group, createdCandidate, createdIdentity)
        providerStateLock.unlock()
        var checkpoint = GroupGenerationMarker(
            cid: cid,
            generation: generation,
            groupId: result.group.groupId(),
            epoch: result.group.epoch(),
            status: "external_join_prepared",
            operationId: nil,
            providerPath: path,
            isResync: result.isResync,
            removedOwnLeafIndex: result.removedOwnLeafIndex
        )
        checkpoint.candidateBaseMarker = baseMarker
        checkpoint.candidateBaseEpoch = baseEpoch
        checkpoint.candidateFenceVersion = 1
        try savePendingGenerationJoin(checkpoint)
        committed = true
        return result
    }

    private func activeGroupEpoch(cid: String) -> UInt64? {
        guard let context = try? generationContext(for: loadGenerationMarker(cid: cid)) else { return nil }
        let group: Group?
        if let marker = loadGenerationMarker(cid: cid), let id = marker.groupId {
            group = try? Group.loadFromStorageWithGroupId(provider: context.provider, groupId: id)
        } else { group = try? Group.loadFromStorage(provider: context.provider, cid: cid) }
        return group?.epoch()
    }

    func assertExternalJoinCandidateCurrent(cid: String) throws {
        assertMutationExecutor()
        guard let pending = loadPendingGenerationJoin(cid: cid), pending.candidateFenceVersion == 1,
            let bytes = pending.candidateBaseMarker else { throw ClientError.Unexpected("External join candidate fence missing") }
        if let active = loadGenerationMarker(cid: cid), active.providerPath == pending.providerPath,
            active.providerPath != nil, active.groupId == pending.groupId, active.generation == pending.generation,
            active.epoch == pending.epoch { return } // Restart after our accepted activation, before receipt retirement.
        let base = try JSONDecoder().decode(GroupGenerationMarker?.self, from: bytes)
        guard base == loadGenerationMarker(cid: cid), pending.candidateBaseEpoch == activeGroupEpoch(cid: cid) else {
            throw ClientError.Unexpected("External join candidate was superseded by Welcome or active state")
        }
    }

    func activateExternalJoinCandidate(cid: String, expected: GroupGenerationMarker, group: Group) throws {
        assertMutationExecutor()
        guard loadPendingGenerationJoin(cid: cid) == expected else { throw ClientError.Unexpected("External join candidate changed") }
        try assertExternalJoinCandidateCurrent(cid: cid)
        guard group.groupId() == expected.groupId, group.epoch() == expected.epoch, group.isOperational() else {
            throw ClientError.Unexpected("External join candidate is not operational")
        }
        try saveGenerationMarker(.init(cid: cid, generation: expected.generation, groupId: expected.groupId,
            epoch: expected.epoch, status: "active", operationId: nil, providerPath: expected.providerPath,
            isResync: expected.isResync, removedOwnLeafIndex: expected.removedOwnLeafIndex))
        if let path = expected.providerPath {
            providerStateLock.lock()
            providerContextByGroupId[group.groupId()] = path
            providerStateLock.unlock()
        }
    }

    func finishExternalJoinCandidate(cid: String, expected: GroupGenerationMarker) throws {
        assertMutationExecutor()
        guard loadPendingGenerationJoin(cid: cid) == expected else { throw ClientError.Unexpected("External join candidate changed") }
        try assertExternalJoinCandidateCurrent(cid: cid)
        guard removePendingGenerationJoin(cid: cid, expected: expected) else { throw ClientError("External join checkpoint retirement failed") }
    }

    func resumeExternalJoinCandidate(cid: String) throws -> ExternalJoinResult? {
        assertMutationExecutor()
        guard let marker = loadPendingGenerationJoin(cid: cid), let body = marker.externalJoinBody,
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
            let encoded = json["commit"] as? String, let commit = Data(base64Encoded: encoded),
            let groupId = marker.groupId else { return nil }
        let context = try generationContext(for: marker)
        let group = try Group.loadFromStorageWithGroupId(provider: context.provider, groupId: groupId)
        providerStateLock.lock()
        externalJoinCandidateContexts[cid] = (group, context.provider, context.identity)
        providerStateLock.unlock()
        let resolvedIsResync = marker.isResync ?? (json["is_resync"] as? Bool) ?? false
        return ExternalJoinResult(
            group: group,
            commit: commit,
            isResync: resolvedIsResync,
            removedOwnLeafIndex: marker.removedOwnLeafIndex
        )
    }

    func generateDeviceIdIfNeeded(for userId: String) {
        _ = deviceIdStore.canonicalDeviceId(for: userId)
    }
    
    func deleteGroup(cid: String) throws {
        assertMutationExecutor()
        invalidateGroupEpoch(cid: cid)
        let marker = loadGenerationMarker(cid: cid)
        receiveCheckpointStore?.invalidateForOutbound(cid: cid, groupId: marker?.groupId)
        var deletedEpoch: UInt64?
        do {
            let group = try loadGroup(with: cid)
            deletedEpoch = group.epoch()
            let provider = try generationProvider(for: group)
            try group.deleteState(provider: provider)
        } catch let error as MlsError {
            guard case .GroupNotFound = error else { throw error }
        }
        guard let marker, marker.generation == 0, loadPendingGenerationJoin(cid: cid) == nil else { return }
        if marker.status == "active" {
            try saveActiveGenerationMarker(retiredLegacyMarker(marker, epoch: deletedEpoch))
            if marker.providerPath == nil, let proof = try legacyWelcomeActivation(cid: cid),
               proof.deviceId == currentDeviceId, proof.epoch == marker.epoch {
                try removeRecoveryCheckpoint(key: legacyWelcomeActivationKey(cid: cid))
            }
        } else if marker.status == "retired", let proof = try legacyWelcomeActivation(cid: cid), proof.retired == marker {
            // A second removal can supersede a Welcome whose native save completed before its anchor.
            if let provider, let group = try primaryLegacyGroup(cid: cid, provider: provider), group.epoch() == proof.epoch {
                try group.deleteState(provider: provider)
            }
            try removeRecoveryCheckpoint(key: legacyWelcomeActivationKey(cid: cid))
        }
    }
    
    func deleteMessage(messageId: String) throws {
        guard let provider else {
            throw ClientError.MlsNoProviderError()
        }
        
    }
    
    func addMembersWithRemovals(in cid: String, removeUserIds: [String], addMembers: [KeyPackage]) throws -> (CommitBundle, RatchetTree, Int) {
        assertMutationExecutor()
        let group = try loadGroup(with: cid)
        receiveCheckpointStore?.invalidateForOutbound(cid: cid, groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)
        if group.hasPendingCommit() {
            throw ClientError.Unexpected("MLS mutation pending; reconcile server ACK before retry")
        }
        traceRemovalLeaves(removeUserIds, group: group)
        log.debug("TTTTT AAAA BEFORE ADD MEMBER WITH REMOVALS, EPOCH: \(group.epoch())")
        let commitBundle = try group.commitMemberAddWithRemovals(provider: provider, sender: identity, removeUserIds: removeUserIds, addMembers: addMembers)
        try group.saveState(provider: provider)
        log.debug("TTTTT AAAA AFTER ADD MEMBER WITH REMOVALS, EPOCH: \(group.epoch())")
        let ratchetTree = group.exportRatchetTree()
        let epoch = Int(group.epoch())
        return (commitBundle, ratchetTree, epoch)
    }

    private func traceRemovalLeaves(_ userIds: [String], group: Group) {
        for target in Set(userIds).sorted() {
            let leaves = group.membersByUserId(userId: target)
            log.info(
                "mls_membership_trace stage=remove_target epoch=\(group.epoch()) target_user=\(target) "
                    + "leaf_count=\(leaves.count) self_leaf_count=\(userId.map { group.membersByUserId(userId: $0).count } ?? 0) "
                    + "operational=\(group.isOperational())",
                subsystems: .mls
            )
            for leaf in leaves {
                log.info("mls_membership_trace stage=remove_leaf epoch=\(group.epoch()) target_user=\(target) leaf=\(leaf.index)", subsystems: .mls)
            }
        }
    }
    
    func removeMembersWithRemovals(in cid: String, removeUserIds: [String]) throws {
        assertMutationExecutor()
        let group = try loadGroup(with: cid)
        receiveCheckpointStore?.invalidateForOutbound(cid: cid, groupId: group.groupId())
        let (provider, identity) = try generationContext(for: group)
        try group.commitMemberRemovals(provider: provider, sender: identity, removeUserIds: removeUserIds)
    }

    /// Commits targeted ghost-leaf eviction by `SHA-256(signature_key)` (OpenMLS Wave 0 / B11B precursor).
    ///
    /// Preserves non-mutating idempotency: when all targeted hashes are already absent (`commitBundle == nil`),
    /// local MLS group state is NOT saved or mutated and `notFoundHashes` lists every absent hash.
    func commitGroupChangesWithSignatureKeyHashes(
        in cid: String,
        removeUserIds: [String] = [],
        removeSignatureKeyHashes: [Data],
        addMembers: [KeyPackage] = [],
        forceSelfUpdate: Bool = false
    ) throws -> CommitGroupChangesResult {
        assertMutationExecutor()
        let group = try loadGroup(with: cid)
        if group.hasPendingCommit() {
            throw ClientError.Unexpected("MLS mutation pending; reconcile server ACK before retry")
        }
        let (provider, identity) = try generationContext(for: group)
        let result = try group.commitGroupChangesWithSignatureKeyHashes(
            provider: provider,
            sender: identity,
            removeUserIds: removeUserIds,
            removeSignatureKeyHashes: removeSignatureKeyHashes,
            addMembers: addMembers,
            forceSelfUpdate: forceSelfUpdate
        )
        if result.commitBundle != nil {
            receiveCheckpointStore?.invalidateForOutbound(cid: cid, groupId: group.groupId())
            try group.saveState(provider: provider)
        }
        return result
    }
}

public extension ClientError {
    class MlsNoProviderError: ClientError, @unchecked Sendable {

    }

    class MlsNoIdentityError: ClientError, @unchecked Sendable {

    }

    class E2eeChannelNotReady: ClientError, @unchecked Sendable {
        init(cid: String, state: E2eeChannelReadiness) {
            super.init("E2EE channel \(cid) is not ready (state: \(state.rawValue)).")
        }
    }
}
