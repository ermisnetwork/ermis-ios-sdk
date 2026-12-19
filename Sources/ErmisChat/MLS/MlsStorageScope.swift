//
// Copyright 2026 Ermis Inc.
//

import CryptoKit
import Foundation

/// Canonical cross-platform v2 storage domain scoping configuration.
///
/// Produces the identical 128-bit lowercase hex `scopeHash` shared across Web TS, `uhm-web-rs`,
/// Android, and iOS (Main App, Notification Service Extension, and Share Extension):
/// ```
/// canonical = "v2\0" + normalizeOrigin(backendBaseUrl) + "\0" + apiKey.trim + "\0" + projectId.trim + "\0" + userId.trim + "\0" + explicitNamespace.trim
/// scopeHash = sha256Hex(utf8(canonical)).prefix(32)
/// ```
public struct MlsStorageScopeConfig: Equatable, Sendable {
    public let backendBaseUrl: String
    public let apiKey: String
    public let projectId: String
    public let userId: String
    public let explicitNamespace: String

    public init(
        backendBaseUrl: String,
        apiKey: String = "",
        projectId: String = "",
        userId: String = "",
        explicitNamespace: String = ""
    ) {
        self.backendBaseUrl = backendBaseUrl
        self.apiKey = apiKey
        self.projectId = projectId
        self.userId = userId
        self.explicitNamespace = explicitNamespace
    }

    public var normalizedOrigin: String {
        MlsStorageScope.normalizeOrigin(backendBaseUrl)
    }

    public var scopeHash: String {
        MlsStorageScope.computeScopeHash(self)
    }

    public var isLegacyProductionOrigin: Bool {
        MlsStorageScope.isLegacyProductionOrigin(backendBaseUrl)
    }
}

public struct MlsStorageScopeMeta: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let backendOrigin: String
    public let apiKey: String
    public let projectId: String
    public let userId: String
    public let scopeHash: String
    public let adoptedFromLegacy: Bool

    public init(
        schemaVersion: Int = 2,
        backendOrigin: String,
        apiKey: String,
        projectId: String,
        userId: String,
        scopeHash: String,
        adoptedFromLegacy: Bool
    ) {
        self.schemaVersion = schemaVersion
        self.backendOrigin = backendOrigin
        self.apiKey = apiKey
        self.projectId = projectId
        self.userId = userId
        self.scopeHash = scopeHash
        self.adoptedFromLegacy = adoptedFromLegacy
    }

    public func matches(_ expected: MlsStorageScopeMeta) -> Bool {
        guard schemaVersion == 2 else { return false }
        guard MlsStorageScope.normalizeOrigin(backendOrigin) == expected.backendOrigin else { return false }
        guard apiKey.trimmingCharacters(in: .whitespacesAndNewlines) == expected.apiKey else { return false }
        let storedUser = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !storedUser.isEmpty, !expected.userId.isEmpty, storedUser != expected.userId {
            return false
        }
        let storedProject = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !storedProject.isEmpty, !expected.projectId.isEmpty, storedProject != expected.projectId {
            return false
        }
        return true
    }
}

public enum MlsStorageScopeError: Error, Equatable {
    case scopeMetadataMismatch(expectedOrigin: String, foundOrigin: String)
}

public enum MlsStorageScope {
    /// Locked legacy adoption allowlist: ONLY `https://api-trieve.ermis.network` may adopt
    /// unstamped pre-v2 legacy stores. All other origins MUST leave legacy files untouched.
    public static let legacyProductionOrigins: [String] = [
        "https://api-trieve.ermis.network"
    ]

    public static let metaFileName = "storage_scope_meta.json"

    public static func normalizeOrigin(_ rawBaseUrl: String) -> String {
        let trimmed = rawBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let hasScheme = trimmed.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) != nil
        let withScheme = hasScheme ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: withScheme),
              let rawScheme = components.scheme?.lowercased(),
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return fallbackNormalizeOrigin(trimmed)
        }
        let port = components.port
        let isDefaultPort = (rawScheme == "https" && (port == nil || port == 443))
            || (rawScheme == "http" && (port == nil || port == 80))
        if isDefaultPort {
            return "\(rawScheme)://\(rawHost)"
        }
        return "\(rawScheme)://\(rawHost):\(port!)"
    }

    private static func fallbackNormalizeOrigin(_ trimmed: String) -> String {
        var lower = trimmed.lowercased()
        while lower.hasSuffix("/") {
            lower.removeLast()
        }
        if lower.hasPrefix("https://"), lower.hasSuffix(":443") {
            return String(lower.dropLast(4))
        }
        if lower.hasPrefix("http://"), lower.hasSuffix(":80") {
            return String(lower.dropLast(3))
        }
        return lower
    }

    public static func computeScopeHash(_ config: MlsStorageScopeConfig) -> String {
        let parts = [
            "v2",
            normalizeOrigin(config.backendBaseUrl),
            config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            config.projectId.trimmingCharacters(in: .whitespacesAndNewlines),
            config.userId.trimmingCharacters(in: .whitespacesAndNewlines),
            config.explicitNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        let canonicalInput = parts.joined(separator: "\u{0}")
        let digest = SHA256.hash(data: Data(canonicalInput.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(32))
    }

    public static func isLegacyProductionOrigin(
        _ rawBaseUrl: String,
        allowlist: [String] = legacyProductionOrigins
    ) -> Bool {
        let normalized = normalizeOrigin(rawBaseUrl)
        guard !normalized.isEmpty else { return false }
        return allowlist.contains { normalizeOrigin($0) == normalized }
    }

    public static func buildScopeMeta(
        _ config: MlsStorageScopeConfig,
        adoptedFromLegacy: Bool
    ) -> MlsStorageScopeMeta {
        MlsStorageScopeMeta(
            schemaVersion: 2,
            backendOrigin: normalizeOrigin(config.backendBaseUrl),
            apiKey: config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            projectId: config.projectId.trimmingCharacters(in: .whitespacesAndNewlines),
            userId: config.userId.trimmingCharacters(in: .whitespacesAndNewlines),
            scopeHash: computeScopeHash(config),
            adoptedFromLegacy: adoptedFromLegacy
        )
    }

    public static func readMeta(at metaURL: URL) -> MlsStorageScopeMeta? {
        guard let data = try? Data(contentsOf: metaURL), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(MlsStorageScopeMeta.self, from: data)
    }

    public static func writeMetaAtomic(_ meta: MlsStorageScopeMeta, to metaURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: metaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(meta)
        try data.write(to: metaURL, options: [.atomic])
    }

    /// Validates an existing `storage_scope_meta.json` sidecar (failing closed on origin/key mismatch)
    /// or writes a fresh sidecar when initializing a scoped directory.
    public static func validateOrStampDirectory(
        _ directoryURL: URL,
        config: MlsStorageScopeConfig,
        adoptedFromLegacy: Bool
    ) throws {
        let metaURL = directoryURL.appendingPathComponent(metaFileName)
        let expected = buildScopeMeta(config, adoptedFromLegacy: adoptedFromLegacy)
        if let existing = readMeta(at: metaURL) {
            guard existing.matches(expected) else {
                throw MlsStorageScopeError.scopeMetadataMismatch(
                    expectedOrigin: expected.backendOrigin,
                    foundOrigin: existing.backendOrigin
                )
            }
            return
        }
        try writeMetaAtomic(expected, to: metaURL)
    }

    /// Atomically copies an SQLite database and its optional `-wal`/`-shm` sidecars to `destinationURL`
    /// without mutating or deleting the source file.
    static func copySqliteTripleAtomically(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: sourceURL.path + suffix)
            guard fm.fileExists(atPath: src.path) else { continue }
            let dst = URL(fileURLWithPath: destinationURL.path + suffix)
            let tmp = dst.deletingLastPathComponent()
                .appendingPathComponent(".\(dst.lastPathComponent).tmp.\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try fm.copyItem(at: src, to: tmp)
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.moveItem(at: tmp, to: dst)
        }
    }
}

/// Key-prefixed `UserDefaults` wrapper that keeps all reads/writes inside the entitled shared
/// App Group `UserDefaults` suite (so Main App, NSE, and ShareExtension stay 100% in sync on iOS)
/// while strictly isolating keys per canonical `scopeHash`.
public final class MlsScopedUserDefaults: UserDefaults {
    private let backing: UserDefaults
    public let keyPrefix: String

    public init(backing: UserDefaults, keyPrefix: String) {
        self.backing = backing
        self.keyPrefix = keyPrefix
        super.init(suiteName: nil)!
    }

    private func prefixed(_ key: String) -> String {
        keyPrefix + key
    }

    public override func object(forKey defaultName: String) -> Any? {
        backing.object(forKey: prefixed(defaultName))
    }

    public override func set(_ value: Any?, forKey defaultName: String) {
        backing.set(value, forKey: prefixed(defaultName))
    }

    public override func removeObject(forKey defaultName: String) {
        backing.removeObject(forKey: prefixed(defaultName))
    }

    public override func string(forKey defaultName: String) -> String? {
        backing.string(forKey: prefixed(defaultName))
    }

    public override func data(forKey defaultName: String) -> Data? {
        backing.data(forKey: prefixed(defaultName))
    }

    public override func array(forKey defaultName: String) -> [Any]? {
        backing.array(forKey: prefixed(defaultName))
    }

    public override func dictionary(forKey defaultName: String) -> [String: Any]? {
        backing.dictionary(forKey: prefixed(defaultName))
    }

    public override func stringArray(forKey defaultName: String) -> [String]? {
        backing.stringArray(forKey: prefixed(defaultName))
    }

    public override func integer(forKey defaultName: String) -> Int {
        backing.integer(forKey: prefixed(defaultName))
    }

    public override func float(forKey defaultName: String) -> Float {
        backing.float(forKey: prefixed(defaultName))
    }

    public override func double(forKey defaultName: String) -> Double {
        backing.double(forKey: prefixed(defaultName))
    }

    public override func bool(forKey defaultName: String) -> Bool {
        backing.bool(forKey: prefixed(defaultName))
    }

    public override func set(_ value: Int, forKey defaultName: String) {
        backing.set(value, forKey: prefixed(defaultName))
    }

    public override func set(_ value: Float, forKey defaultName: String) {
        backing.set(value, forKey: prefixed(defaultName))
    }

    public override func set(_ value: Double, forKey defaultName: String) {
        backing.set(value, forKey: prefixed(defaultName))
    }

    public override func set(_ value: Bool, forKey defaultName: String) {
        backing.set(value, forKey: prefixed(defaultName))
    }

    public override func dictionaryRepresentation() -> [String: Any] {
        let all = backing.dictionaryRepresentation()
        var filtered: [String: Any] = [:]
        for (key, value) in all where key.hasPrefix(keyPrefix) {
            filtered[String(key.dropFirst(keyPrefix.count))] = value
        }
        return filtered
    }
}
