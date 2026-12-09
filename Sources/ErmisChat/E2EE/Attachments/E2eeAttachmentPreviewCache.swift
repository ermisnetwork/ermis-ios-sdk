//
// Copyright 2026 Ermis Inc.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Process-local plaintext preview cache. Decrypted previews must not be written to Core Data or
/// another persistent cache; encrypted R2 ciphertext is cached separately in
/// `E2eeAttachmentEncryptedPreviewDiskCache` so relaunches and memory-warning recoveries decrypt
/// locally without repeating `/download-grant` or R2 network requests.
public final class E2eeAttachmentPreviewCache {
    public static let shared = E2eeAttachmentPreviewCache()

    public static let didInsertPreviewNotification = Notification.Name("network.ermis.e2ee.attachmentPreviewDidInsert")
    public static let didFailPreviewNotification = Notification.Name("network.ermis.e2ee.attachmentPreviewDidFail")
    public static let previewAssetIdUserInfoKey = "previewAssetId"
    public static let attachmentIdUserInfoKey = "attachmentId"

    static let totalCostLimit = 48 * 1024 * 1024
    static let countLimit = 256
    static let maximumEntryCost = 4 * 1024 * 1024

    enum CacheError: Error {
        case invalidImage
        case decodedImageTooLarge
    }

    private final class Entry {
        let data: Data
        let generation: String
        let cost: Int
        var lastAccessOrder: UInt64

        init(data: Data, cost: Int, accessOrder: UInt64) {
            self.data = data
            self.cost = cost
            self.lastAccessOrder = accessOrder
            generation = UUID().uuidString
        }
    }

    // Use an explicit bounded LRU map instead of Foundation `NSCache`, because `NSCache`
    // internally purges 100% of entries on `UIApplication.didEnterBackgroundNotification`,
    // causing every E2EE preview to reload with spinners on foreground resume.
    private let cacheLock = NSLock()
    private var entriesByAssetId: [String: Entry] = [:]
    private var totalCost: Int = 0
    private var accessCounter: UInt64 = 0
    private var previewAssetIdByAttachmentId: [String: String] = [:]

    private let requestHandlerLock = NSLock()
    private var previewRequestHandlers: [UUID: (_ attachmentId: AttachmentId, _ opaqueURL: URL) -> Void] = [:]

    private init() {
#if canImport(UIKit)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(removeAll),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
#endif
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func data(for assetId: String) -> Data? {
        value(for: assetId)?.data
    }

    func value(for assetId: String) -> (data: Data, generation: String)? {
        cacheLock.withLock {
            guard let entry = entriesByAssetId[assetId] else { return nil }
            accessCounter &+= 1
            entry.lastAccessOrder = accessCounter
            return (entry.data, entry.generation)
        }
    }

    public static func opaqueAttachmentId(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "ermis-e2ee-attachment" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let attachmentId = parts.first, !attachmentId.isEmpty else { return nil }
        return attachmentId
    }

    public func data(forOpaqueURL url: URL) -> Data? {
        guard let attachmentId = Self.opaqueAttachmentId(from: url) else { return nil }
        let previewAssetId: String? = cacheLock.withLock {
            previewAssetIdByAttachmentId[attachmentId]
        }
        guard let previewAssetId else { return nil }
        return data(for: previewAssetId)
    }

    func registerAlias(attachmentId: String, previewAssetId: String) {
        cacheLock.withLock {
            previewAssetIdByAttachmentId[attachmentId] = previewAssetId
        }
    }

    @discardableResult
    func registerPreviewRequestHandler(
        _ handler: @escaping (_ attachmentId: AttachmentId, _ opaqueURL: URL) -> Void
    ) -> UUID {
        let id = UUID()
        requestHandlerLock.withLock {
            previewRequestHandlers[id] = handler
        }
        return id
    }

    func removePreviewRequestHandler(_ id: UUID) {
        requestHandlerLock.withLock {
            previewRequestHandlers.removeValue(forKey: id)
        }
    }

    /// Requests on-demand hydration for a visible timeline E2EE preview that missed memory cache.
    public func requestPreviewIfNeeded(for attachmentId: AttachmentId, opaqueURL: URL) {
        guard data(forOpaqueURL: opaqueURL) == nil else { return }
        let handlers = requestHandlerLock.withLock { Array(previewRequestHandlers.values) }
        handlers.forEach { $0(attachmentId, opaqueURL) }
    }

    func notifyPreviewAvailable(assetId: String, attachmentId: String?) {
        var userInfo: [AnyHashable: Any] = [Self.previewAssetIdUserInfoKey: assetId]
        if let attachmentId {
            userInfo[Self.attachmentIdUserInfoKey] = attachmentId
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: Self.didInsertPreviewNotification,
                object: self,
                userInfo: userInfo
            )
        }
    }

    func notifyPreviewFailed(assetId: String?, attachmentId: String?) {
        var userInfo: [AnyHashable: Any] = [:]
        if let assetId {
            userInfo[Self.previewAssetIdUserInfoKey] = assetId
        }
        if let attachmentId {
            userInfo[Self.attachmentIdUserInfoKey] = attachmentId
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: Self.didFailPreviewNotification,
                object: self,
                userInfo: userInfo
            )
        }
    }

    /// Stores compressed preview bytes while charging the cache for the memory required by the
    /// decoded bitmap. Charging `data.count` here substantially undercounts JPEG previews and can
    /// let a long Channel Info grid exceed its intended decoded-image budget.
    @discardableResult
    func insert(_ data: Data, for assetId: String, attachmentId: String? = nil) throws -> String {
        guard let decodedCost = Self.decodedCost(for: data) else {
            throw CacheError.invalidImage
        }
        guard decodedCost <= Self.maximumEntryCost else {
            throw CacheError.decodedImageTooLarge
        }
        let generation: String = cacheLock.withLock {
            if let existing = entriesByAssetId.removeValue(forKey: assetId) {
                totalCost = max(0, totalCost - existing.cost)
            }
            accessCounter &+= 1
            let entry = Entry(data: data, cost: decodedCost, accessOrder: accessCounter)
            entriesByAssetId[assetId] = entry
            totalCost += decodedCost
            if let attachmentId {
                previewAssetIdByAttachmentId[attachmentId] = assetId
            }
            evictIfNeededLocked()
            return entry.generation
        }
        notifyPreviewAvailable(assetId: assetId, attachmentId: attachmentId)
        return generation
    }

    private func evictIfNeededLocked() {
        while entriesByAssetId.count > Self.countLimit || totalCost > Self.totalCostLimit {
            guard let oldest = entriesByAssetId.min(by: { $0.value.lastAccessOrder < $1.value.lastAccessOrder }) else {
                break
            }
            entriesByAssetId.removeValue(forKey: oldest.key)
            totalCost = max(0, totalCost - oldest.value.cost)
        }
    }

    static func decodedCost(for data: Data) -> Int? {
#if canImport(UIKit)
        guard let image = UIImage(data: data), let cgImage = image.cgImage else { return nil }
        let bytesPerRow = cgImage.bytesPerRow > 0 ? cgImage.bytesPerRow : cgImage.width * 4
        let (cost, overflow) = bytesPerRow.multipliedReportingOverflow(by: cgImage.height)
        return overflow ? nil : cost
#else
        return nil
#endif
    }

    /// Clears all cached plaintext previews (for example on logout or account switch).
    public func clear() {
        removeAll()
    }

    @objc private func removeAll() {
        cacheLock.withLock {
            entriesByAssetId.removeAll()
            totalCost = 0
            previewAssetIdByAttachmentId.removeAll()
        }
    }
}

/// Bounded LRU disk cache storing **only encrypted R2 preview ciphertext** (never plaintext).
/// Keyed by verified `cipher_sha256` so cold launches and memory-warning recoveries decrypt
/// locally without repeating `/download-grant` or R2 network fetches.
final class E2eeAttachmentEncryptedPreviewDiskCache {
    static let shared = E2eeAttachmentEncryptedPreviewDiskCache()
    static let maxDiskBytes: UInt64 = 64 * 1024 * 1024

    private let directoryURL: URL
    private let maxBytes: UInt64
    private let ioQueue = DispatchQueue(label: "network.ermis.e2ee.encrypted-preview-disk-cache", qos: .utility)

    init(directoryURL: URL? = nil, maxBytes: UInt64 = E2eeAttachmentEncryptedPreviewDiskCache.maxDiskBytes) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = caches.appendingPathComponent("ErmisE2eeEncryptedPreviews", isDirectory: true)
        }
        self.maxBytes = maxBytes
    }

    static func validatedHexKey(_ sha256: String) -> String? {
        let lowered = sha256.lowercased()
        guard lowered.count == 64,
              lowered.unicodeScalars.allSatisfy({
                  ("0"..."9").contains($0) || ("a"..."f").contains($0)
              }) else {
            return nil
        }
        return lowered
    }

    private func fileURL(forSha256 sha256: String) -> URL? {
        guard let key = Self.validatedHexKey(sha256) else { return nil }
        return directoryURL.appendingPathComponent("\(key).enc", isDirectory: false)
    }

    func cachedCiphertextURL(forSha256 sha256: String, expectedSize: UInt64) -> URL? {
        guard let url = fileURL(forSha256: sha256) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? NSNumber,
              fileSize.uint64Value == expectedSize else {
            return nil
        }
        let now = Date()
        ioQueue.async {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
        return url
    }

    func storeVerifiedCiphertext(from sourceURL: URL, sha256: String) {
        guard let destination = fileURL(forSha256: sha256) else { return }
        guard let data = try? Data(contentsOf: sourceURL, options: .mappedIfSafe) else { return }
        ioQueue.async { [directoryURL, maxBytes] in
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                var dirValues = URLResourceValues()
                dirValues.isExcludedFromBackup = true
                var mutableDir = directoryURL
                try? mutableDir.setResourceValues(dirValues)

                let tmpURL = directoryURL.appendingPathComponent(UUID().uuidString + ".tmp")
                try data.write(to: tmpURL, options: .atomic)
#if os(iOS)
                try? fm.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: tmpURL.path
                )
#endif
                if fm.fileExists(atPath: destination.path) {
                    try? fm.removeItem(at: destination)
                }
                try fm.moveItem(at: tmpURL, to: destination)
                Self.trimIfNeeded(in: directoryURL, maxBytes: maxBytes)
            } catch {
                // Best-effort cache write; failures never block rendering.
            }
        }
    }

    func clearAll() {
        ioQueue.sync {
            try? FileManager.default.removeItem(at: directoryURL)
        }
    }

    private static func trimIfNeeded(in directoryURL: URL, maxBytes: UInt64) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        struct EntryInfo {
            let url: URL
            let size: UInt64
            let modifiedAt: Date
        }

        var entries: [EntryInfo] = []
        var totalBytes: UInt64 = 0
        for url in urls where url.pathExtension == "enc" {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let size = UInt64(max(0, values.fileSize ?? 0))
            let modified = values.contentModificationDate ?? .distantPast
            entries.append(EntryInfo(url: url, size: size, modifiedAt: modified))
            totalBytes += size
        }

        guard totalBytes > maxBytes else { return }
        let targetBytes = (maxBytes * 4) / 5
        for entry in entries.sorted(by: { $0.modifiedAt < $1.modifiedAt }) {
            guard totalBytes > targetBytes else { break }
            try? fm.removeItem(at: entry.url)
            totalBytes = totalBytes > entry.size ? (totalBytes - entry.size) : 0
        }
    }
}
