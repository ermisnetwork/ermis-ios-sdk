//
// Copyright 2026 Ermis Inc.
//

import CoreData
import CryptoKit
import Darwin
import Foundation
import open_mls_ios

@_silgen_name("flock")
private func nseE2eeFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// PA4 Phase 4B: App Group opt-in preference controlling whether iOS NSE attempts bounded
/// Level 2 wake-to-decrypt for E2EE push notifications. Defaults to `false` (Level 1 placeholder).
public enum NseE2eePreviewSettings {
    public static let preferenceKey = "network.ermis.e2ee.notification_preview_enabled"

    private static func defaults(appGroupIdentifier: String?) -> UserDefaults {
        if let appGroupIdentifier, !appGroupIdentifier.isEmpty,
           let shared = UserDefaults(suiteName: appGroupIdentifier) {
            return shared
        }
        return .standard
    }

    public static func isEnabled(appGroupIdentifier: String?) -> Bool {
        defaults(appGroupIdentifier: appGroupIdentifier).bool(forKey: preferenceKey)
    }

    public static func setEnabled(_ enabled: Bool, appGroupIdentifier: String?) {
        let store = defaults(appGroupIdentifier: appGroupIdentifier)
        store.set(enabled, forKey: preferenceKey)
        store.synchronize()
    }
}

/// Atomic plaintext handoff record written by NSE Lite Reader into the shared App Group so
/// the Main App can hydrate `MessageDecryptDTO` without ever displaying
/// "Encrypted message unavailable" for a message previously decrypted during push wake.
public struct NseE2eePlaintextHandoffEntry: Codable, Equatable {
    public let messageId: String
    public let cid: String
    public let scopeCid: String
    public let ciphertextSha256Hex: String
    public let payload: E2ePayload
    public let createdAtUnixMs: Int64

    public init(
        messageId: String,
        cid: String,
        scopeCid: String,
        ciphertextSha256Hex: String,
        payload: E2ePayload,
        createdAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.messageId = messageId
        self.cid = cid
        self.scopeCid = scopeCid
        self.ciphertextSha256Hex = ciphertextSha256Hex
        self.payload = payload
        self.createdAtUnixMs = createdAtUnixMs
    }

    public var ciphertextSha256Data: Data? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(ciphertextSha256Hex.count / 2)
        var idx = ciphertextSha256Hex.startIndex
        while idx < ciphertextSha256Hex.endIndex {
            let next = ciphertextSha256Hex.index(idx, offsetBy: 2, limitedBy: ciphertextSha256Hex.endIndex)
            guard let next, let byte = UInt8(ciphertextSha256Hex[idx..<next], radix: 16) else {
                return nil
            }
            bytes.append(byte)
            idx = next
        }
        return bytes.isEmpty ? nil : Data(bytes)
    }
}

/// File-backed atomic handoff journal under `<storageRoot>/nse-e2ee-handoff/<userNamespace>/`.
/// Uses `.atomic` + `.completeFileProtectionUntilFirstUserAuthentication` (zero SQLite lock
/// contention across processes, safe on lock screen).
public final class NseE2eePlaintextHandoffJournal {
    public let directoryURL: URL
    private let fileManager: FileManager

    public init(storageRootURL: URL, userId: String, fileManager: FileManager = .default) {
        let userNamespace = SHA256.hash(data: Data(userId.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        self.directoryURL = storageRootURL
            .appendingPathComponent("nse-e2ee-handoff", isDirectory: true)
            .appendingPathComponent(userNamespace, isDirectory: true)
        self.fileManager = fileManager
    }

    private func fileURL(for messageId: String) -> URL {
        let key = SHA256.hash(data: Data(messageId.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directoryURL.appendingPathComponent("\(key).json", isDirectory: false)
    }

    public func writeAtomic(_ entry: NseE2eePlaintextHandoffEntry) throws {
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(entry)
        let target = fileURL(for: entry.messageId)
        #if os(iOS)
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: target, options: [.atomic])
        #endif
    }

    public func read(messageId: String) -> NseE2eePlaintextHandoffEntry? {
        let target = fileURL(for: messageId)
        guard let data = try? Data(contentsOf: target) else { return nil }
        return try? JSONDecoder().decode(NseE2eePlaintextHandoffEntry.self, from: data)
    }

    /// Reads and atomically removes all pending handoff entries for Main App consumption.
    public func consumeAll() -> [NseE2eePlaintextHandoffEntry] {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var consumed: [NseE2eePlaintextHandoffEntry] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let entry = try? JSONDecoder().decode(NseE2eePlaintextHandoffEntry.self, from: data) {
                consumed.append(entry)
            }
            try? fileManager.removeItem(at: url)
        }
        return consumed
    }
}

/// Bounded non-blocking cross-process advisory `flock` lock.
/// Always unlocked & closed BEFORE `contentHandler` runs so iOS never raises `0xdead10cc`.
public final class NseE2eeProcessLock {
    private var fd: Int32 = -1

    public init() {}

    public func tryAcquire(lockURL: URL, timeout: TimeInterval = 1.5) -> Bool {
        let parent = lockURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { return false }
        _ = Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC)

        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if nseE2eeFlock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                self.fd = descriptor
                return true
            }
            let err = errno
            if err != EWOULDBLOCK && err != EINTR {
                Darwin.close(descriptor)
                return false
            }
            if Date() >= deadline {
                Darwin.close(descriptor)
                return false
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }

    public func release() {
        guard fd >= 0 else { return }
        _ = nseE2eeFlock(fd, LOCK_UN)
        Darwin.close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}

/// PA4 Phase 4B: Lightweight, opt-in, fail-closed E2EE push decryption reader for iOS NSE.
///
/// Key invariants:
/// - NEVER instantiates a full `ErmisClient` with `shouldInitializeMls = true` inside NSE's 24 MB budget.
/// - Checks `NseE2eePreviewSettings.isEnabled` first (off by default).
/// - Acquires `NseE2eeProcessLock` (`flock`, max 1.5 s) AND `MlsProviderScopeLease` (immediately
///   yields `.alreadyOwned` if Main App is active) and releases BOTH + closes SQLite FDs in `defer`
///   before returning so `0xdead10cc` cannot occur.
/// - Uses `Group.decryptApplicationBatchDeferred(msgs:)` (zero SQLite ratchet writes on disk) AND
///   persists verified plaintext to `NseE2eePlaintextHandoffJournal` for Main App consumption.
/// - Fails closed to `nil` (Level 1 `"🔒 Encrypted message"`) on any lock contention, timeout,
///   missing cursor/group, epoch mismatch, External Join / PIN need, or decode error.
public enum NseE2eeLiteReader {
    public struct PreviewResult: Equatable {
        public let text: String
        public let payload: E2ePayload

        public init(text: String, payload: E2ePayload) {
            self.text = text
            self.payload = payload
        }
    }

    public static let defaultTimeout: TimeInterval = 4.0
    public static let defaultLockTimeout: TimeInterval = 1.5
    public static let level1EncryptedPlaceholder = "New message"

    public static func formatPreviewText(from payload: E2ePayload) -> String? {
        let trimmed = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if payload.stickerUrl != nil {
            return "Sticker"
        }
        if !payload.e2eeAttachments.isEmpty {
            let count = payload.e2eeAttachments.count
            let mimes: [String] = payload.e2eeAttachments.compactMap { manifest in
                for asset in manifest.assets {
                    if let mime = asset.display?["mime_type"]?.stringValue ?? asset.display?["content_type"]?.stringValue {
                        return mime.lowercased()
                    }
                    if let kind = asset.display?["type"]?.stringValue {
                        return kind.lowercased()
                    }
                }
                return nil
            }
            if mimes.contains(where: { $0.hasPrefix("audio/") || $0 == "audio" || $0 == "voiceRecording" }) {
                return "🎤 Voice message"
            }
            let hasImage = mimes.contains(where: { $0.hasPrefix("image/") || $0 == "image" })
            let hasVideo = mimes.contains(where: { $0.hasPrefix("video/") || $0 == "video" })
            if hasImage && hasVideo {
                return "📷 \(count) photos & videos"
            }
            if hasVideo {
                return count > 1 ? "🎥 \(count) videos" : "🎥 Video"
            }
            if hasImage {
                return count > 1 ? "📷 \(count) photos" : "📷 Photo"
            }
            return count > 1 ? "📎 \(count) files" : "📎 File"
        }
        if !payload.attachments.isEmpty {
            return payload.attachments.count > 1 ? "📎 \(payload.attachments.count) files" : "📎 File"
        }
        return nil
    }

    /// Pure in-memory zero-mutation decrypt helper using `Provider.newWithPath` + `Group.loadFromStorage`
    /// + `Group.decryptApplicationBatchDeferred(msgs:)` (NEVER calls `group.saveState(provider:)`).
    /// Also acquires `MlsProviderScopeLease` + `NseE2eeProcessLock` and releases all handles before returning.
    public static func decryptSingleCiphertextInMemory(
        databaseURL: URL,
        lockURL: URL,
        scopeCid: String,
        groupId: Data? = nil,
        expectedEpoch: UInt64?,
        ciphertext: Data,
        lockTimeout: TimeInterval = defaultLockTimeout
    ) -> E2ePayload? {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return nil
        }

        let processLock = NseE2eeProcessLock()
        guard processLock.tryAcquire(lockURL: lockURL, timeout: lockTimeout) else {
            return nil
        }
        defer { processLock.release() }

        // Fail closed immediately if Main App currently owns the OpenMLS provider lease.
        guard let scopeLease = try? MlsProviderScopeLease(databaseURL: databaseURL) else {
            return nil
        }
        defer { _ = scopeLease }

        // Inner scope ensures OpenMLS Group & Provider close SQLite descriptors BEFORE releasing locks.
        let decodedPayload: E2ePayload? = {
            guard let provider = try? Provider.newWithPath(dbPath: databaseURL.path) else {
                return nil
            }
            let group: Group
            if let groupId, !groupId.isEmpty,
               let loaded = try? Group.loadFromStorageWithGroupId(provider: provider, groupId: groupId) {
                group = loaded
            } else if let loaded = try? Group.loadFromStorage(provider: provider, cid: scopeCid) {
                group = loaded
            } else {
                return nil
            }
            guard group.isOperational() else {
                return nil
            }
            if let expectedEpoch, group.epoch() != expectedEpoch {
                // Epoch mismatch (commit arrived or External Join / PIN needed) -> fail closed to Level 1.
                return nil
            }
            guard let batch = try? group.decryptApplicationBatchDeferred(msgs: [ciphertext]),
                  batch.failedIndex == nil,
                  let item = batch.messages.first,
                  let content = item.content,
                  let payload = try? JSONDecoder().decode(E2ePayload.self, from: content) else {
                return nil
            }
            return payload
        }()

        return decodedPayload
    }

    /// Bounded end-to-end Level 2 wake-to-decrypt entry point invoked by `NotificationService`.
    public static func attemptBoundedDecrypt(
        client: ErmisClient,
        scopeCid: String,
        channelCid: String,
        messageId: String,
        refreshToken: String? = nil,
        onTokenRefreshed: ((Token, String?) -> Void)? = nil,
        timeout: TimeInterval = defaultTimeout
    ) async -> PreviewResult? {
        guard NseE2eePreviewSettings.isEnabled(appGroupIdentifier: client.config.applicationGroupIdentifier) else {
            return nil
        }
        guard !scopeCid.isEmpty, !messageId.isEmpty,
              let userId = client.currentUserId, !userId.isEmpty,
              let storageRoot = client.config.mlsStorageFolderURL else {
            return nil
        }

        // 1. Fast-path: check Core Data MessageDecryptDTO (if Main App already decrypted)
        if let cachedPayload: E2ePayload = client.databaseContainer.backgroundReadOnlyContext.performAndWait({
            let map = try? MessageDecryptDTO.load(
                messageIds: [messageId],
                context: client.databaseContainer.backgroundReadOnlyContext
            )
            return try? map?[messageId]?.asPayload()
        }), let previewText = formatPreviewText(from: cachedPayload) {
            return PreviewResult(text: previewText, payload: cachedPayload)
        }

        // 2. Fast-path: check existing App Group Handoff Journal
        let journal = NseE2eePlaintextHandoffJournal(storageRootURL: storageRoot, userId: userId)
        if let entry = journal.read(messageId: messageId),
           let previewText = formatPreviewText(from: entry.payload) {
            return PreviewResult(text: previewText, payload: entry.payload)
        }

        // 3. Require existing local OpenMLS DB + saved composite sync cursor (never bootstrap/external-join in NSE)
        let userNamespace = SHA256.hash(data: Data(userId.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let mlsDir = storageRoot.appendingPathComponent("mls", isDirectory: true)
        let dbURL = mlsDir.appendingPathComponent("ermis_mls_\(userNamespace).db")
        let lockURL = mlsDir.appendingPathComponent(".nse-e2ee-lite.lock")
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            return nil
        }

        let resolvedDefaults = client.config.resolvedUserDefaults
        guard let cursor = loadSavedScopeCursor(defaults: resolvedDefaults, userId: userId, scopeCid: scopeCid) else {
            return nil
        }

        let generationGroupId = loadGenerationGroupId(defaults: resolvedDefaults, userId: userId, scopeCid: scopeCid)
        let boundedTimeout = min(max(timeout, 0.5), 4.5)

        // 4. Bounded single-scope POST /v1/e2ee/scope_sync (with optional 1-shot refresh on 401)
        let syncPayload = await withBoundedTimeout(seconds: boundedTimeout) {
            await fetchSingleScopeSync(
                client: client,
                scopeCid: scopeCid,
                cursor: cursor,
                refreshToken: refreshToken,
                onTokenRefreshed: onTokenRefreshed
            )
        }
        guard let syncPayload,
              let scopeData = syncPayload.channels[scopeCid] else {
            return nil
        }

        guard let target = findTargetCiphertext(events: scopeData.events, messageId: messageId) else {
            return nil
        }

        // 5. Lightweight zero-mutation OpenMLS decrypt under cross-process lock + scope lease
        guard let payload = decryptSingleCiphertextInMemory(
            databaseURL: dbURL,
            lockURL: lockURL,
            scopeCid: scopeCid,
            groupId: generationGroupId,
            expectedEpoch: target.epoch,
            ciphertext: target.ciphertext,
            lockTimeout: min(defaultLockTimeout, boundedTimeout / 2.0)
        ), let previewText = formatPreviewText(from: payload) else {
            return nil
        }

        // 6. Atomic plaintext handoff journal write for Main App
        let shaHex = SHA256.hash(data: target.ciphertext)
            .map { String(format: "%02x", $0) }
            .joined()
        let entry = NseE2eePlaintextHandoffEntry(
            messageId: messageId,
            cid: channelCid,
            scopeCid: scopeCid,
            ciphertextSha256Hex: shaHex,
            payload: payload
        )
        try? journal.writeAtomic(entry)

        return PreviewResult(text: previewText, payload: payload)
    }

    private static func loadSavedScopeCursor(
        defaults: UserDefaults,
        userId: String,
        scopeCid: String
    ) -> ScopeSyncCursorPayload? {
        guard let userCursors = defaults.dictionary(forKey: MlsClient.cursorKey)?[userId] as? [String: Any],
              let raw = userCursors[scopeCid] else {
            return nil
        }
        if let dict = raw as? [String: String],
           let createdAt = dict["created_at"],
           let eventId = dict["event_id"] {
            return ScopeSyncCursorPayload(createdAt: createdAt, eventId: eventId)
        }
        if let ms = (raw as? NSNumber)?.int64Value {
            let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return ScopeSyncCursorPayload(
                createdAt: formatter.string(from: date),
                eventId: "00000000-0000-0000-0000-000000000000"
            )
        }
        return nil
    }

    private static func loadGenerationGroupId(
        defaults: UserDefaults,
        userId: String,
        scopeCid: String
    ) -> Data? {
        let markerKey = "ermis_e2e_group_generation_marker_v1"
        guard let byUser = defaults.dictionary(forKey: markerKey)?[userId] as? [String: Data],
              let data = byUser[scopeCid],
              let marker = try? JSONDecoder().decode(MlsClient.GroupGenerationMarker.self, from: data) else {
            return nil
        }
        return marker.groupId
    }

    private static func findTargetCiphertext(
        events: [E2eSyncEventEnvelope],
        messageId: String
    ) -> (ciphertext: Data, epoch: UInt64?)? {
        for envelope in events.reversed() {
            switch envelope.event {
            case .application(let app) where app.id == messageId:
                if let bytes = app.mlsCiphertext, !bytes.isEmpty {
                    let epoch = app.mlsEpoch.flatMap { $0 >= 0 ? UInt64($0) : nil }
                    return (Data(bytes), epoch)
                }
            case .messageUpdated(let upd) where upd.message.id == messageId:
                if let bytes = upd.message.encryptedData, !bytes.isEmpty {
                    let epoch = upd.message.mlsEpoch.flatMap { $0 >= 0 ? UInt64($0) : nil }
                    return (Data(bytes), epoch)
                }
            default:
                continue
            }
        }
        return nil
    }

    private static func fetchSingleScopeSync(
        client: ErmisClient,
        scopeCid: String,
        cursor: ScopeSyncCursorPayload,
        refreshToken: String?,
        onTokenRefreshed: ((Token, String?) -> Void)?
    ) async -> E2eSyncPayload? {
        let body = E2eSyncRequestBody(cursors: [scopeCid: cursor], limit: 25)
        let telemetry = client.syncStartupTelemetry
        let scopeSyncSpan = telemetry.beginStartupPhase(.scopeSync)
        defer { scopeSyncSpan.end() }
        let scopeKey = SyncStartupTelemetry.scopeKey(for: [scopeCid])
        let syncKind = SyncStartupTelemetry.classifySyncKind(for: .e2eSync) ?? .globalSync
        func makeEndpoint(retryCount: Int) -> Endpoint<E2eSyncPayload> {
            var endpoint = Endpoint<E2eSyncPayload>.e2eSync(body: body)
            let handle = telemetry.beginSyncCall(
                syncKind: syncKind,
                trigger: .pushNotification,
                scopeCount: 1,
                scopeKey: scopeKey
            )
            if retryCount > 0 {
                handle.setRetryCount(retryCount)
            }
            endpoint.localSyncTelemetryContext = SyncTelemetryRequestContext(
                telemetry: telemetry,
                handle: handle,
                deferRecording: false
            )
            return endpoint
        }
        do {
            return try await client.apiClient.request(endpoint: makeEndpoint(retryCount: 0))
        } catch {
            // Bounded single-shot token refresh when access token expired during sleep.
            let statusCode = (error as? ErmisApiError)?.httpStatusCode
                ?? ((error as? ClientError)?.underlyingError as? ErmisApiError)?.httpStatusCode
            guard statusCode == 401,
                  let refreshToken, !refreshToken.isEmpty,
                  let currentToken = client.currentToken else {
                return nil
            }
            guard let refreshed: AuthenticationPayload = try? await withCheckedThrowingContinuation({ continuation in
                client.ermisRefreshToken(currentToken, refreshToken: refreshToken) { result in
                    continuation.resume(with: result)
                }
            }), let newToken = try? Token(rawValue: refreshed.token) else {
                return nil
            }
            client.setToken(token: newToken)
            onTokenRefreshed?(newToken, refreshed.refreshToken)
            return try? await client.apiClient.request(endpoint: makeEndpoint(retryCount: 1))
        }
    }

    private static func withBoundedTimeout<T>(
        seconds: TimeInterval,
        operation: @escaping () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                let ns = UInt64(max(0.1, seconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
